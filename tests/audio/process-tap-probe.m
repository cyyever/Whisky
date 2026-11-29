/*
 * Silent macOS CoreAudio Process Tap acoustic & continuity probe.
 *
 * Captures real post-AudioUnit stereo float32 PCM from a target PID while
 * muting audible speaker playback (CATapMutedWhenTapped), then prints peak,
 * RMS, active frame count, and the longest interior silence dropout gap
 * (to catch buffer underruns / crackling deterministically).
 *
 * Usage: process-tap-probe <pid> [duration_ms]
 */
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <Foundation/Foundation.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <unistd.h>

static OSStatus wait_for_process_object(pid_t pid, AudioObjectID *out_obj, int max_wait_ms)
{
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyTranslatePIDToProcessObject,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    int elapsed = 0;

    while (elapsed <= max_wait_ms) {
        AudioObjectID obj = kAudioObjectUnknown;
        UInt32 size = sizeof(obj);
        OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr,
                                                 sizeof(pid), &pid, &size, &obj);
        if (st == noErr && obj != kAudioObjectUnknown) {
            AudioObjectPropertyAddress run_addr = {
                kAudioProcessPropertyIsRunningOutput,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain,
            };
            UInt32 running = 0, rsz = sizeof(running);
            if (AudioObjectGetPropertyData(obj, &run_addr, 0, NULL, &rsz, &running) == noErr && running) {
                *out_obj = obj;
                return noErr;
            }
        }
        usleep(50000);
        elapsed += 50;
    }

    /* Fall back to returning the process object even if muted/not yet flagged running. */
    AudioObjectID obj = kAudioObjectUnknown;
    UInt32 size = sizeof(obj);
    OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr,
                                             sizeof(pid), &pid, &size, &obj);
    if (st == noErr && obj != kAudioObjectUnknown) {
        *out_obj = obj;
        return noErr;
    }
    return st != noErr ? st : -1;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "Usage: %s <pid> [duration_ms]\n", argv[0]);
            return 2;
        }
        pid_t pid = (pid_t)atoi(argv[1]);
        int duration_ms = argc > 2 ? atoi(argv[2]) : 1200;
        if (duration_ms < 200) duration_ms = 200;

        AudioObjectID proc_obj = kAudioObjectUnknown;
        OSStatus st = wait_for_process_object(pid, &proc_obj, 2000);
        if (st != noErr || proc_obj == kAudioObjectUnknown) {
            fprintf(stderr, "TAP_ERROR translate_pid status=%d\n", (int)st);
            return 1;
        }

        CATapDescription *desc = [[CATapDescription alloc] initStereoMixdownOfProcesses:@[@(proc_obj)]];
        desc.name = @"WhiskyAcousticTestTap";
        desc.privateTap = YES;
        desc.muteBehavior = CATapMutedWhenTapped;

        AudioObjectID tap_id = kAudioObjectUnknown;
        st = AudioHardwareCreateProcessTap(desc, &tap_id);
        if (st != noErr || tap_id == kAudioObjectUnknown) {
            fprintf(stderr, "TAP_UNAVAILABLE create_tap status=%d\n", (int)st);
            return 3;
        }

        NSString *tap_uid = desc.UUID.UUIDString;
        NSString *agg_uid = [NSString stringWithFormat:@"com.whisky.test.tap.%d.%u", getpid(), arc4random()];
        NSDictionary *agg_desc = @{
            @kAudioAggregateDeviceNameKey: @"WhiskyAcousticTestAgg",
            @kAudioAggregateDeviceUIDKey: agg_uid,
            @kAudioAggregateDeviceIsPrivateKey: @YES,
            @kAudioAggregateDeviceTapListKey: @[
                @{
                    @kAudioSubTapUIDKey: tap_uid,
                    @kAudioSubTapDriftCompensationKey: @NO,
                }
            ],
            @kAudioAggregateDeviceTapAutoStartKey: @YES,
        };

        AudioObjectID agg_id = kAudioObjectUnknown;
        st = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg_desc, &agg_id);
        if (st != noErr || agg_id == kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tap_id);
            fprintf(stderr, "TAP_ERROR create_agg status=%d\n", (int)st);
            return 1;
        }

        __block uint64_t total_frames = 0;
        __block uint64_t active_frames = 0;
        __block uint64_t left_active = 0;
        __block uint64_t right_active = 0;
        __block double left_peak = 0.0, right_peak = 0.0;
        __block double left_sumsq = 0.0, right_sumsq = 0.0;
        __block int seen_active = 0;
        __block uint64_t cur_zero_gap = 0;
        __block uint64_t max_zero_gap = 0;

        AudioDeviceIOProcID io_proc = NULL;
        st = AudioDeviceCreateIOProcIDWithBlock(&io_proc, agg_id, NULL,
            ^(const AudioTimeStamp *inNow,
              const AudioBufferList *inInputData,
              const AudioTimeStamp *inInputTime,
              AudioBufferList *outOutputData,
              const AudioTimeStamp *inOutputTime) {
                (void)inNow; (void)inInputTime; (void)outOutputData; (void)inOutputTime;
                if (!inInputData || inInputData->mNumberBuffers == 0) return;

                if (inInputData->mNumberBuffers == 1 &&
                    inInputData->mBuffers[0].mNumberChannels >= 2 &&
                    inInputData->mBuffers[0].mData) {
                    const float *s = (const float *)inInputData->mBuffers[0].mData;
                    uint32_t ch = inInputData->mBuffers[0].mNumberChannels;
                    uint32_t frames = inInputData->mBuffers[0].mDataByteSize / (ch * (uint32_t)sizeof(float));
                    for (uint32_t i = 0; i < frames; ++i) {
                        double l = fabs((double)s[i * ch]);
                        double r = fabs((double)s[i * ch + 1]);
                        total_frames++;
                        if (l > left_peak) left_peak = l;
                        if (r > right_peak) right_peak = r;
                        left_sumsq += l * l;
                        right_sumsq += r * r;
                        if (l > 1e-5) left_active++;
                        if (r > 1e-5) right_active++;
                        if (l > 1e-5 || r > 1e-5) {
                            active_frames++;
                            if (seen_active && cur_zero_gap > max_zero_gap)
                                max_zero_gap = cur_zero_gap;
                            cur_zero_gap = 0;
                            seen_active = 1;
                        } else if (seen_active) {
                            cur_zero_gap++;
                        }
                    }
                } else if (inInputData->mNumberBuffers >= 2 &&
                           inInputData->mBuffers[0].mData &&
                           inInputData->mBuffers[1].mData) {
                    const float *lp = (const float *)inInputData->mBuffers[0].mData;
                    const float *rp = (const float *)inInputData->mBuffers[1].mData;
                    uint32_t frames = inInputData->mBuffers[0].mDataByteSize / (uint32_t)sizeof(float);
                    for (uint32_t i = 0; i < frames; ++i) {
                        double l = fabs((double)lp[i]);
                        double r = fabs((double)rp[i]);
                        total_frames++;
                        if (l > left_peak) left_peak = l;
                        if (r > right_peak) right_peak = r;
                        left_sumsq += l * l;
                        right_sumsq += r * r;
                        if (l > 1e-5) left_active++;
                        if (r > 1e-5) right_active++;
                        if (l > 1e-5 || r > 1e-5) {
                            active_frames++;
                            if (seen_active && cur_zero_gap > max_zero_gap)
                                max_zero_gap = cur_zero_gap;
                            cur_zero_gap = 0;
                            seen_active = 1;
                        } else if (seen_active) {
                            cur_zero_gap++;
                        }
                    }
                }
            });

        if (st == noErr && io_proc) {
            AudioDeviceStart(agg_id, io_proc);
            usleep((useconds_t)duration_ms * 1000u);
            AudioDeviceStop(agg_id, io_proc);
            AudioDeviceDestroyIOProcID(agg_id, io_proc);
        }

        AudioHardwareDestroyAggregateDevice(agg_id);
        AudioHardwareDestroyProcessTap(tap_id);

        if (st != noErr) {
            fprintf(stderr, "TAP_ERROR ioproc status=%d\n", (int)st);
            return 1;
        }

        double l_rms = total_frames ? sqrt(left_sumsq / (double)total_frames) : 0.0;
        double r_rms = total_frames ? sqrt(right_sumsq / (double)total_frames) : 0.0;
        printf("frames=%llu active=%llu l_active=%llu r_active=%llu l_peak=%.6f r_peak=%.6f l_rms=%.6f r_rms=%.6f max_gap=%llu\n",
               (unsigned long long)total_frames,
               (unsigned long long)active_frames,
               (unsigned long long)left_active,
               (unsigned long long)right_active,
               left_peak, right_peak, l_rms, r_rms,
               (unsigned long long)max_zero_gap);
        return 0;
    }
}
