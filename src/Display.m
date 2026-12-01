#import "Display.h"
#import "Frame.h"
#import <AVFoundation/AVFoundation.h>
#import <notify.h>
#import <sys/mman.h>
#import <sys/file.h>
#import <unistd.h>
#import <sys/stat.h>

@implementation RelayDisplay {
    int _fd, _token;
    RelayFrames *_shared;
    AVSampleBufferRenderSynchronizer *_sync;
    AVSampleBufferAudioRenderer *_audio;
    CMAudioFormatDescriptionRef _audioFormat;
    NSMutableData *_incoming;
    dispatch_source_t _audioSource;
    AVSampleBufferDisplayLayer *_layer;
    CVPixelBufferPoolRef _pool;
    uint32_t _width,_height,_type;
    uint64_t _sequence;
    NSUInteger _count;
    CFTimeInterval _since;
    dispatch_queue_t _queue;
    BOOL _seen;
    id<NSObject> _activity;
    BOOL _metricsPending;
    NSInteger _lastDrops, _lastTotal;
    NSUInteger _overwritten;
    NSString *_renderStats;
    CMVideoFormatDescriptionRef _videoFormat;
    NSMutableArray *_pendingVideo;
    BOOL _requestingVideo;
    CMTime _lastVideoPTS;
    dispatch_queue_t _audioQueue;
}
@synthesize window=_window, stats=_stats;
- (instancetype)initWithDirectory:(NSURL *)directory signal:(NSString *)signal {
    if(!(self=[super init]))return nil;
    _fd=-1; _token=-1;
    NSURL *file=[directory URLByAppendingPathComponent:@"video"];
    _fd=open(file.fileSystemRepresentation,O_RDWR|O_CREAT|O_EXCL,0600);
    if(_fd<0 || ftruncate(_fd,sizeof(RelayFrames))) return nil;
    void *ptr=mmap(NULL,sizeof(RelayFrames),PROT_READ|PROT_WRITE,MAP_SHARED,_fd,0);
    if(ptr==MAP_FAILED)return nil;
    _shared=ptr;
    _window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,640,360) styleMask:NSWindowStyleMaskBorderless|NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    _window.title=@"Relay • iPhone";
    _window.releasedWhenClosed=NO;
    _window.movableByWindowBackground=YES;
    _window.hasShadow=NO;
    _window.backgroundColor=NSColor.blackColor;
    _window.contentView.wantsLayer=YES;
    _layer=[AVSampleBufferDisplayLayer layer];
    _layer.videoGravity=AVLayerVideoGravityResizeAspect;
    _window.contentView.layer=_layer;
    [_window center]; [_window orderFront:nil];
    _stats=@"Waiting for iPhone";
    dispatch_queue_attr_t attributes=dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INITIATED,0);
    _queue=dispatch_queue_create("studio.relay.preview",attributes);
    _audioQueue=dispatch_queue_create("studio.relay.pcm",attributes);
    _pendingVideo=[NSMutableArray new];
    _lastVideoPTS=kCMTimeInvalid;
    _sync=[AVSampleBufferRenderSynchronizer new];
    _sync.delaysRateChangeUntilHasSufficientMediaData=NO;
    _audio=[AVSampleBufferAudioRenderer new];
    [_sync addRenderer:_layer.sampleBufferRenderer];
    [_sync addRenderer:_audio];
    CMTime now=CMClockGetTime(CMClockGetHostTimeClock());
    [_sync setRate:1 time:now atHostTime:now];
    AudioStreamBasicDescription pcm={.mSampleRate=44100,.mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked,
        .mBytesPerPacket=4,.mFramesPerPacket=1,.mBytesPerFrame=4,.mChannelsPerFrame=2,.mBitsPerChannel=16};
    if(CMAudioFormatDescriptionCreate(NULL,&pcm,0,NULL,0,NULL,NULL,&_audioFormat)!=noErr)return nil;
    NSURL *pipe=[directory URLByAppendingPathComponent:@"audio"];
    if(mkfifo(pipe.fileSystemRepresentation,0600))return nil;
    int audioFD=open(pipe.fileSystemRepresentation,O_RDWR|O_NONBLOCK);
    if(audioFD<0)return nil;
    _incoming=[NSMutableData new];
    _audioSource=dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,audioFD,0,_audioQueue);
    __weak RelayDisplay *weak=self;
    dispatch_source_set_event_handler(_audioSource,^{[weak readAudio:audioFD];});
    dispatch_source_set_cancel_handler(_audioSource,^{close(audioFD);});
    dispatch_resume(_audioSource);
    if(notify_register_dispatch(signal.UTF8String,&_token,_queue,^(int token){ [weak receive]; })!=NOTIFY_STATUS_OK)return nil;
    _activity=[NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep|NSActivityLatencyCritical reason:@"Present live iPhone audio and video"];
    return self;
}
- (void)fitWidth:(uint32_t)width height:(uint32_t)height {
    NSScreen *screen=_window.screen ?: NSScreen.mainScreen;
    NSRect bounds=NSInsetRect(screen.visibleFrame,8,8);
    CGFloat scale=MIN(1.0/screen.backingScaleFactor,MIN(bounds.size.width/width,bounds.size.height/height));
    NSSize size=NSMakeSize(round(width*scale),round(height*scale));
    NSRect old=_window.frame;
    NSPoint origin=NSMakePoint(MAX(NSMinX(bounds),MIN(NSMaxX(bounds)-size.width,NSMidX(old)-size.width/2)),
                               MAX(NSMinY(bounds),MIN(NSMaxY(bounds)-size.height,NSMidY(old)-size.height/2)));
    _window.contentAspectRatio=NSMakeSize(width,height);
    [_window setFrame:(NSRect){origin,size} display:YES];
}
- (void)readAudio:(int)fd {
    uint8_t bytes[16384];
    ssize_t n;
    while((n=read(fd,bytes,sizeof(bytes)))>0)[_incoming appendBytes:bytes length:n];
    NSUInteger used=0;
    while(_incoming.length-used>=sizeof(RelayAudioPacket)) {
        RelayAudioPacket header;
        const uint8_t *start=(const uint8_t *)_incoming.bytes+used;
        memcpy(&header,start,sizeof(header));
        if(!header.size || header.size%4 || header.size>1024*1024){[_incoming setLength:0];return;}
        if(_incoming.length-used<sizeof(header)+header.size)break;
        if(header.discontinuity || _audio.status==AVQueuedSampleBufferRenderingStatusFailed)[_audio flush];
        CMBlockBufferRef block=NULL;
        CMSampleBufferRef sample=NULL;
        CMSampleTimingInfo timing={CMTimeMake(1,44100),CMTimeMake(header.timeNs,NSEC_PER_SEC),kCMTimeInvalid};
        size_t bytesPerSample=4;
        if(!CMBlockBufferCreateWithMemoryBlock(NULL,NULL,header.size,NULL,NULL,0,header.size,0,&block) &&
           !CMBlockBufferReplaceDataBytes(start+sizeof(header),block,0,header.size) &&
           !CMSampleBufferCreateReady(NULL,block,_audioFormat,header.size/4,1,&timing,1,&bytesPerSample,&sample)){
            [_audio enqueueSampleBuffer:sample];
            CFRelease(sample);
        }
        if(block)CFRelease(block);
        used+=sizeof(header)+header.size;
    }
    if(used)[_incoming replaceBytesInRange:NSMakeRange(0,used) withBytes:NULL length:0];
}
- (void)receive {
    // A notification can represent several frames. Drain them in source order.
    for(unsigned i=0;i<RELAY_SLOTS;i++){
        if(!_shared || flock(_fd,LOCK_SH))return;
        if(!_shared->active || _shared->sequence==_sequence){
            BOOL blank=!_shared->active && _seen;
            if(!_shared->active)_sequence=_shared->sequence;
            flock(_fd,LOCK_UN);
            if(blank){
                _seen=NO;_count=0;_since=0;
                [self clearVideoQueue];
                [_layer.sampleBufferRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:nil];
                dispatch_async(_audioQueue,^{[self->_audio flush];});
                dispatch_async(dispatch_get_main_queue(),^{self->_stats=@"Waiting for iPhone";});
            }
            return;
        }
        if(_shared->sequence-_sequence>RELAY_SLOTS){
            _overwritten+=_shared->sequence-_sequence-RELAY_SLOTS;
            _sequence=_shared->sequence-RELAY_SLOTS;
        }
        RelayFrame *frame=&_shared->frames[_sequence%RELAY_SLOTS];
        _sequence++;
        [self enqueueLockedFrame:frame];
    }
}
- (void)enqueueLockedFrame:(RelayFrame *)f {
    uint32_t w=f->width,h=f->height,type=f->fullRange?kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    if(!w || !h || (uint64_t)w*h+2ull*((w+1)/2)*((h+1)/2)>RELAY_CAPACITY){flock(_fd,LOCK_UN);return;}
    BOOL resized=w!=_width || h!=_height;
    if(resized || type!=_type || !_pool) {
        if(_pool)CVPixelBufferPoolRelease(_pool);
        _pool=NULL;
        NSDictionary *attrs=@{(id)kCVPixelBufferWidthKey:@(w),(id)kCVPixelBufferHeightKey:@(h),
            (id)kCVPixelBufferPixelFormatTypeKey:@(type),(id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
        if(@available(macOS 26.0,*)){
            NSMutableDictionary *preferred=[_layer.sampleBufferRenderer.recommendedPixelBufferAttributes mutableCopy];
            if(preferred){[preferred addEntriesFromDictionary:attrs];attrs=preferred;}
        }
        CVPixelBufferPoolCreate(NULL,NULL,(__bridge CFDictionaryRef)attrs,&_pool);
        _width=w; _height=h; _type=type;
    }
    CVPixelBufferRef pb=NULL;
    if(!_pool || CVPixelBufferPoolCreatePixelBuffer(NULL,_pool,&pb)!=kCVReturnSuccess){flock(_fd,LOCK_UN);return;}
    if(CVPixelBufferLockBaseAddress(pb,0)!=kCVReturnSuccess){flock(_fd,LOCK_UN);CVPixelBufferRelease(pb);return;}
    uint8_t *src=f->pixels;
    for(int p=0;p<2;p++){
        size_t bytes=p?2*((w+1)/2):w,rows=p?(h+1)/2:h;
        size_t stride=CVPixelBufferGetBytesPerRowOfPlane(pb,p);
        uint8_t *dst=CVPixelBufferGetBaseAddressOfPlane(pb,p);
        if(stride==bytes){memcpy(dst,src,bytes*rows);src+=bytes*rows;}
        else for(size_t row=0;row<rows;row++,src+=bytes,dst+=stride)memcpy(dst,src,bytes);
    }
    uint32_t matrix=f->matrix;
    int64_t timeNs=f->timeNs; _seen=YES;
    flock(_fd,LOCK_UN);
    CVPixelBufferUnlockBaseAddress(pb,0);
    CVBufferSetAttachment(pb,kCVImageBufferYCbCrMatrixKey,matrix==601?kCVImageBufferYCbCrMatrix_ITU_R_601_4:matrix==2020?kCVImageBufferYCbCrMatrix_ITU_R_2020:kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    if(resized)dispatch_async(dispatch_get_main_queue(),^{[self fitWidth:w height:h];});
    CMSampleBufferRef sample=NULL;
    if(_videoFormat && !CMVideoFormatDescriptionMatchesImageBuffer(_videoFormat,pb)){
        CFRelease(_videoFormat); _videoFormat=NULL;
    }
    if(!_videoFormat)CMVideoFormatDescriptionCreateForImageBuffer(NULL,pb,&_videoFormat);
    CMSampleTimingInfo timing={kCMTimeInvalid,CMTimeMake(timeNs,NSEC_PER_SEC),kCMTimeInvalid};
    if(_videoFormat &&
       !CMSampleBufferCreateReadyWithImageBuffer(NULL,pb,_videoFormat,&timing,&sample)){
        AVSampleBufferVideoRenderer *renderer=_layer.sampleBufferRenderer;
        if(renderer.requiresFlushToResumeDecoding ||
           (CMTIME_IS_VALID(_lastVideoPTS) && CMTimeCompare(timing.presentationTimeStamp,_lastVideoPTS)<0)){
            [self clearVideoQueue];
            [renderer flush];
        }
        _lastVideoPTS=timing.presentationTimeStamp;
        if(@available(macOS 14.4,*))[renderer expectMonotonicallyIncreasingUpcomingSampleBufferPresentationTimes];
        if(!_pendingVideo.count && renderer.readyForMoreMediaData){
            [renderer enqueueSampleBuffer:sample];
        }else{
            // Keep at most half a second at the requested maximum frame rate.
            if(_pendingVideo.count>=30){[_pendingVideo removeObjectAtIndex:0];_overwritten++;}
            [_pendingVideo addObject:(__bridge id)sample];
            if(!_requestingVideo){
                _requestingVideo=YES;
                __weak RelayDisplay *weak=self;
                [renderer requestMediaDataWhenReadyOnQueue:_queue usingBlock:^{[weak drainVideo];}];
            }
        }
        _count++;
        CFRelease(sample);
    }
    CVPixelBufferRelease(pb);
    double now=CACurrentMediaTime();
    if(!_since)_since=now;
    if(now-_since>=1){
        [self updateRendererMetrics];
        NSString *s=[NSString stringWithFormat:@"%u × %u · %.0f fps input%@",w,h,_count/(now-_since),_renderStats ?: @""];
        if(_overwritten)s=[s stringByAppendingFormat:@" · %lu missed before display",(unsigned long)_overwritten];
        dispatch_async(dispatch_get_main_queue(),^{self->_stats=s;});
        _count=0; _since=now;
    }
}
- (void)clearVideoQueue {
    if(_requestingVideo){[_layer.sampleBufferRenderer stopRequestingMediaData];_requestingVideo=NO;}
    [_pendingVideo removeAllObjects];
    _lastVideoPTS=kCMTimeInvalid;
}
- (void)drainVideo {
    AVSampleBufferVideoRenderer *renderer=_layer.sampleBufferRenderer;
    while(_pendingVideo.count && renderer.readyForMoreMediaData){
        [renderer enqueueSampleBuffer:(__bridge CMSampleBufferRef)_pendingVideo.firstObject];
        [_pendingVideo removeObjectAtIndex:0];
    }
    if(!_pendingVideo.count && _requestingVideo){[renderer stopRequestingMediaData];_requestingVideo=NO;}
}
- (void)updateRendererMetrics {
    if (@available(macOS 14.4,*)) {
        if(_metricsPending)return;
        _metricsPending=YES;
        [_layer.sampleBufferRenderer loadVideoPerformanceMetricsWithCompletionHandler:^(AVVideoPerformanceMetrics *metrics){
            dispatch_async(self->_queue,^{
                self->_metricsPending=NO;
                if(!metrics)return;
                NSInteger total=metrics.totalNumberOfFrames,drops=metrics.numberOfDroppedFrames;
                NSInteger frames=total-self->_lastTotal;
                if(frames>0 && drops>=self->_lastDrops)
                    self->_renderStats=[NSString stringWithFormat:@" · %ld/%ld dropped by display",(long)(drops-self->_lastDrops),(long)frames];
                else self->_renderStats=nil;
                self->_lastTotal=total; self->_lastDrops=drops;
            });
        }];
    }
}
- (void)finish {
    if(_token>=0){notify_cancel(_token);_token=-1;}
    if(_audioSource)dispatch_source_cancel(_audioSource);
    if(_queue)dispatch_sync(_queue,^{[self clearVideoQueue];});
    if(_audioQueue)dispatch_sync(_audioQueue,^{});
    [_sync setRate:0 time:kCMTimeInvalid];
    [_audio flush];
    if(_activity){[NSProcessInfo.processInfo endActivity:_activity];_activity=nil;}
    [_window orderOut:nil];
}
- (void)dealloc {
    if(_token>=0)notify_cancel(_token);
    if(_audioSource)dispatch_source_cancel(_audioSource);
    if(_videoFormat)CFRelease(_videoFormat);
    if(_audioFormat)CFRelease(_audioFormat);
    if(_pool)CVPixelBufferPoolRelease(_pool);
    if(_shared)munmap(_shared,sizeof(RelayFrames));
    if(_fd>=0)close(_fd);
}
@end
