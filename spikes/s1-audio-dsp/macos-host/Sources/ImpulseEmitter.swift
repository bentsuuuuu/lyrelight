import CoreAudio
import Foundation

/// Runs a pure-C Core Audio output IOProc on the default output device that emits
/// periodic 80 Hz bass-kick impulses and prints exact Mach host timestamps to stdout:
///   KICK <index> <write_host_ns> <present_host_ns>
///
/// Running this as a child process lets the parent's Core Audio Process Tap exclude itself
/// while capturing real cross-process system audio through the exact HAL mixdown path.
enum ImpulseEmitterRunner {
    static func run(kicks: UInt32, intervalSec: Double) -> Int32 {
        let outDevID = CoreAudioHelper.getDefaultOutputDeviceID()
        guard outDevID != AudioObjectID(kAudioObjectUnknown) else {
            fputs("EMITTER_ERROR no default output device available\n", stderr)
            return 2
        }

        let sr = CoreAudioHelper.getNominalSampleRate(outDevID)
        let format = CoreAudioHelper.getStreamFormat(outDevID, scope: kAudioDevicePropertyScopeOutput)
        let channels = format?.mChannelsPerFrame ?? 2
        let isNonInterleaved = ((format?.mFormatFlags ?? 0) & kAudioFormatFlagIsNonInterleaved) != 0
        let name = CoreAudioHelper.getDeviceStringProperty(outDevID, selector: kAudioObjectPropertyName) ?? "Unknown"

        guard let ctx = lyre_emitter_new(sr, channels, isNonInterleaved ? 1 : 0, intervalSec, kicks) else {
            fputs("EMITTER_ERROR failed to allocate emitter context\n", stderr)
            return 3
        }
        defer { lyre_emitter_free(ctx) }

        var ioProcID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcID(
            outDevID,
            lyre_emitter_ioproc,
            UnsafeMutableRawPointer(ctx),
            &ioProcID
        )
        guard createStatus == noErr, let validProcID = ioProcID else {
            fputs("EMITTER_ERROR AudioDeviceCreateIOProcID failed status=\(createStatus)\n", stderr)
            return 4
        }
        defer {
            _ = AudioDeviceStop(outDevID, validProcID)
            _ = AudioDeviceDestroyIOProcID(outDevID, validProcID)
        }

        let startStatus = AudioDeviceStart(outDevID, validProcID)
        guard startStatus == noErr else {
            fputs("EMITTER_ERROR AudioDeviceStart failed status=\(startStatus)\n", stderr)
            return 5
        }

        print("EMITTER_READY device=\"\(name)\" sr=\(Int(sr)) ch=\(channels) nonInterleaved=\(isNonInterleaved) kicks=\(kicks)")
        fflush(stdout)

        var ev = LyreKickEvent(kick_index: 0, write_host_ns: 0, present_host_ns: 0)
        while lyre_emitter_is_done(ctx) == 0 {
            while lyre_emitter_pop_event(ctx, &ev) != 0 {
                print("KICK \(ev.kick_index) \(ev.write_host_ns) \(ev.present_host_ns)")
                fflush(stdout)
            }
            usleep(2_000)
        }
        while lyre_emitter_pop_event(ctx, &ev) != 0 {
            print("KICK \(ev.kick_index) \(ev.write_host_ns) \(ev.present_host_ns)")
            fflush(stdout)
        }

        print("EMITTER_DONE")
        fflush(stdout)
        return 0
    }
}
