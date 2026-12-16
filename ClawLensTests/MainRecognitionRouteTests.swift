import AVFoundation
import Testing
@testable import ClawLens

struct MainRecognitionRouteTests {
    private func format(rate: Double = 48_000, channels: AVAudioChannelCount = 1) -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
    }

    @Test func outputOnlyChangesPreserveTheRunningMicrophoneTap() {
        let installed = format()
        for reason: AVAudioSession.RouteChangeReason in [.override, .categoryChange] {
            #expect(!SpeechRecognitionService.shouldRestartAfterRouteChange(
                reason, installedInputFormat: installed, currentInputFormat: format()
            ))
        }
    }

    @Test func outputChangesStillRestartWhenTheMicrophoneFormatChanges() {
        let installed = format()
        for reason: AVAudioSession.RouteChangeReason in [.override, .categoryChange] {
            for current in [format(rate: 16_000), format(channels: 2)] {
                #expect(SpeechRecognitionService.shouldRestartAfterRouteChange(
                    reason, installedInputFormat: installed, currentInputFormat: current
                ))
            }
        }
    }

    @Test func anUnknownInstalledFormatDoesNotSuppressRecovery() {
        for reason: AVAudioSession.RouteChangeReason in [.override, .categoryChange] {
            #expect(SpeechRecognitionService.shouldRestartAfterRouteChange(
                reason, installedInputFormat: nil, currentInputFormat: format()
            ))
        }
    }

    @Test func anUnavailableMicrophoneDoesNotSuppressRecovery() {
        let unavailable = AVAudioFormat()
        #expect(unavailable.sampleRate == 0)
        #expect(unavailable.channelCount == 0)
        for reason: AVAudioSession.RouteChangeReason in [.override, .categoryChange] {
            #expect(SpeechRecognitionService.shouldRestartAfterRouteChange(
                reason, installedInputFormat: unavailable, currentInputFormat: unavailable
            ))
        }
    }

    @Test func realDeviceAndTopologyChangesKeepTheirExistingRecovery() {
        let installed = format()
        for reason: AVAudioSession.RouteChangeReason in [
            .newDeviceAvailable, .oldDeviceUnavailable, .routeConfigurationChange
        ] {
            #expect(SpeechRecognitionService.shouldRestartAfterRouteChange(
                reason, installedInputFormat: installed, currentInputFormat: format()
            ))
        }
    }

    @Test func unrelatedNotificationsDoNotTearDownRecognition() {
        let installed = format()
        for reason: AVAudioSession.RouteChangeReason in [.unknown, .wakeFromSleep, .noSuitableRouteForCategory] {
            #expect(!SpeechRecognitionService.shouldRestartAfterRouteChange(
                reason, installedInputFormat: installed, currentInputFormat: format()
            ))
        }
    }
}
