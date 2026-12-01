#import "Frame.h"
#include <gst/video/video.h>
#include <gst/base/gstbasetransform.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <notify.h>
#include <gst/base/gstbasesink.h>
#include <CoreMedia/CoreMedia.h>
#include <errno.h>

// UxPlay maps both AirPlay tracks to GStreamer clock time. Translate that deadline
// into the Core Media host clock before either track crosses into the UI process.
static int64_t presentationTime(GstElement *element,const GstSegment *segment,GstBuffer *buffer) {
    GstClock *clock=gst_element_get_clock(element);
    int64_t now=CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()),GST_SECOND,kCMTimeRoundingMethod_Default).value;
    if(!clock)return now+RELAY_PLAYOUT_NS;
    GstClockTime reading=gst_clock_get_time(clock);
    gst_object_unref(clock);
    GstClockTime base=gst_element_get_base_time(element);
    GstClockTime pts=GST_BUFFER_PTS(buffer);
    GstClockTime running=GST_CLOCK_TIME_IS_VALID(pts) && segment->format==GST_FORMAT_TIME ?
        gst_segment_to_running_time(segment,GST_FORMAT_TIME,pts):GST_CLOCK_TIME_NONE;
    if(GST_CLOCK_TIME_IS_VALID(running) && GST_CLOCK_TIME_IS_VALID(base))
        now += GST_CLOCK_DIFF(reading,base+running);
    return now+RELAY_PLAYOUT_NS;
}

typedef struct { GstBaseTransform parent; GstVideoInfo video; int fd; RelayFrames *frame; } RelayOutput;
typedef struct { GstBaseTransformClass parent; } RelayOutputClass;
G_DEFINE_TYPE(RelayOutput,relay_output,GST_TYPE_BASE_TRANSFORM)
static void signalReader(void) {
    const char *name=g_getenv("RELAY_FRAME_SIGNAL");
    if(name) notify_post(name);
}
static gboolean start(GstBaseTransform *base) {
    RelayOutput *self=(RelayOutput *)base;
    const char *path=g_getenv("RELAY_FRAME_FILE");
    if(!path) return FALSE;
    self->fd=open(path,O_RDWR);
    struct stat info;
    if(self->fd<0) return FALSE;
    if(fstat(self->fd,&info)==0 && info.st_size==sizeof(RelayFrames)) {
        void *map=mmap(NULL,sizeof(RelayFrames),PROT_READ|PROT_WRITE,MAP_SHARED,self->fd,0);
        if(map!=MAP_FAILED) { self->frame=map; return TRUE; }
    }
    close(self->fd); self->fd=-1; return FALSE;
}
static gboolean stop(GstBaseTransform *base) {
    RelayOutput *self=(RelayOutput *)base;
    if(self->frame) {
        if(flock(self->fd,LOCK_EX)==0) { self->frame->active=0; flock(self->fd,LOCK_UN); signalReader(); }
        munmap(self->frame,sizeof(RelayFrames)); self->frame=NULL;
    }
    if(self->fd>=0) close(self->fd);
    self->fd=-1; return TRUE;
}
static gboolean caps(GstBaseTransform *base,GstCaps *in,GstCaps *out) {
    RelayOutput *self=(RelayOutput *)base;
    if(!gst_video_info_from_caps(&self->video,in))return FALSE;
    return TRUE;
}
static GstFlowReturn publish(GstBaseTransform *base,GstBuffer *buffer) {
    RelayOutput *self=(RelayOutput *)base;
    int64_t timeNs=presentationTime(GST_ELEMENT(base),&base->segment,buffer);
    GstVideoFrame video;
    if(!gst_video_frame_map(&video,&self->video,buffer,GST_MAP_READ)) return GST_FLOW_ERROR;
    guint w=video.info.width,h=video.info.height;
    guint uvWidth=2*((w+1)/2),uvHeight=(h+1)/2;
    if((uint64_t)w*h+(uint64_t)uvWidth*uvHeight <= RELAY_CAPACITY && flock(self->fd,LOCK_EX)==0) {
        RelayFrame *dst=&self->frame->frames[self->frame->sequence % RELAY_SLOTS];
        dst->timeNs=timeNs;
        uint8_t *out=dst->pixels;
        for(int plane=0;plane<2;plane++) {
            uint8_t *in=GST_VIDEO_FRAME_PLANE_DATA(&video,plane);
            guint bytes=plane?uvWidth:w, rows=plane?uvHeight:h;
            gint stride=GST_VIDEO_FRAME_PLANE_STRIDE(&video,plane);
            if(stride==(gint)bytes) { memcpy(out,in,bytes*rows); out+=bytes*rows; }
            else for(guint row=0;row<rows;row++,out+=bytes,in+=stride) memcpy(out,in,bytes);
        }
        dst->width=w; dst->height=h; self->frame->active=1; self->frame->sequence++;
        dst->fullRange=video.info.colorimetry.range==GST_VIDEO_COLOR_RANGE_0_255;
        dst->matrix=video.info.colorimetry.matrix==GST_VIDEO_COLOR_MATRIX_BT601?601:
                    video.info.colorimetry.matrix==GST_VIDEO_COLOR_MATRIX_BT2020?2020:709;
        flock(self->fd,LOCK_UN); signalReader();
    }
    gst_video_frame_unmap(&video);
    return GST_FLOW_OK;
}
static void relay_output_class_init(RelayOutputClass *klass) {
    GstBaseTransformClass *bt=GST_BASE_TRANSFORM_CLASS(klass);
    bt->start=start; bt->stop=stop; bt->set_caps=caps; bt->transform_ip=publish;
    GstElementClass *element=GST_ELEMENT_CLASS(klass);
    gst_element_class_set_static_metadata(element,"Relay stream output","Filter/Video","Publish iPhone frames to Relay","Relay");
    GstCaps *format=gst_caps_from_string("video/x-raw,format=NV12");
    gst_element_class_add_pad_template(element,gst_pad_template_new("sink",GST_PAD_SINK,GST_PAD_ALWAYS,format));
    gst_element_class_add_pad_template(element,gst_pad_template_new("src",GST_PAD_SRC,GST_PAD_ALWAYS,format));
    gst_caps_unref(format);
}
static void relay_output_init(RelayOutput *self) { self->fd=-1; gst_base_transform_set_in_place(GST_BASE_TRANSFORM(self),TRUE); }
typedef struct { GstBaseSink parent; int fd; } RelayAudio;
typedef struct { GstBaseSinkClass parent; } RelayAudioClass;
G_DEFINE_TYPE(RelayAudio,relay_audio,GST_TYPE_BASE_SINK)
static gboolean audioStart(GstBaseSink *base) {
    RelayAudio *self=(RelayAudio *)base;
    const char *path=g_getenv("RELAY_AUDIO_FILE");
    self->fd=path?open(path,O_WRONLY|O_NONBLOCK):-1;
    if(self->fd<0)return FALSE;
    if(fcntl(self->fd,F_SETFL,0)<0){close(self->fd);self->fd=-1;return FALSE;}
    return TRUE;
}
static gboolean audioStop(GstBaseSink *base) {
    RelayAudio *self=(RelayAudio *)base;
    if(self->fd>=0)close(self->fd);
    self->fd=-1;return TRUE;
}
static gboolean writeAll(int fd,const void *bytes,size_t length) {
    const uint8_t *cursor=bytes;
    while(length){
        ssize_t n=write(fd,cursor,length);
        if(n<0 && errno==EINTR)continue;
        if(n<=0)return FALSE;
        cursor+=n;length-=n;
    }
    return TRUE;
}
static GstFlowReturn sendAudio(GstBaseSink *base,GstBuffer *buffer) {
    RelayAudio *self=(RelayAudio *)base;
    GstMapInfo map;
    if(!gst_buffer_map(buffer,&map,GST_MAP_READ))return GST_FLOW_ERROR;
    gboolean ok=map.size<=1024*1024 && map.size%4==0;
    RelayAudioPacket header={presentationTime(GST_ELEMENT(base),&base->segment,buffer),(uint32_t)map.size,
                             GST_BUFFER_FLAG_IS_SET(buffer,GST_BUFFER_FLAG_DISCONT)};
    if(ok && map.size)ok=writeAll(self->fd,&header,sizeof(header)) && writeAll(self->fd,map.data,map.size);
    gst_buffer_unmap(buffer,&map);
    return ok?GST_FLOW_OK:GST_FLOW_ERROR;
}
static void relay_audio_class_init(RelayAudioClass *klass) {
    GstBaseSinkClass *sink=GST_BASE_SINK_CLASS(klass);
    sink->start=audioStart;sink->stop=audioStop;sink->render=sendAudio;
    GstElementClass *element=GST_ELEMENT_CLASS(klass);
    gst_element_class_set_static_metadata(element,"Relay timed audio","Sink/Audio","Send timestamped PCM to Relay","Relay");
    GstCaps *caps=gst_caps_from_string("audio/x-raw,format=S16LE,layout=interleaved,rate=44100,channels=2");
    gst_element_class_add_pad_template(element,gst_pad_template_new("sink",GST_PAD_SINK,GST_PAD_ALWAYS,caps));
    gst_caps_unref(caps);
}
static void relay_audio_init(RelayAudio *self){self->fd=-1;}
static gboolean registerOutput(GstPlugin *plugin) {
    return gst_element_register(plugin,"relayoutput",GST_RANK_NONE,relay_output_get_type()) &&
           gst_element_register(plugin,"relayaudio",GST_RANK_NONE,relay_audio_get_type());
}
#define PACKAGE "relayoutput"
GST_PLUGIN_DEFINE(GST_VERSION_MAJOR,GST_VERSION_MINOR,relayoutput,"Relay synchronized output",registerOutput,"2.7","LGPL","Relay","https://gstreamer.freedesktop.org")
