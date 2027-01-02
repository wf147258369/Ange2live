import AngelLiveCore
#if canImport(KSPlayer)
import KSPlayer
#endif

public enum KSPlayerLiveReconnectPolicy: Sendable {
    /// Preserve the plugin/resolver live semantic and allow KSPlayer's live reconnect path.
    case playerManaged
    /// Disable KSPlayer's internal live reconnect; AngelLive's recovery coordinator rebuilds the session.
    case applicationManaged
}

public struct KSPlayerAppliedSessionConfiguration {
    public let plan: RoomPlaybackPlan
    public let playerTypes: [any MediaPlayerProtocol.Type]
    public let effectiveIsLive: Bool
}

/// Applies one resolved stream to one KSOptions instance without mutating global defaults.
public enum KSPlayerSessionConfigurator {
    @MainActor
    public static func apply(
        quality: LiveQualityDetail,
        to options: KSOptions,
        fallbackUserAgent: String,
        liveReconnectPolicy: KSPlayerLiveReconnectPolicy
    ) -> KSPlayerAppliedSessionConfiguration {
        let plan = RoomPlaybackResolver.resolvePlan(selectedQuality: quality)
        let mediaTransform = quality.playbackHints?.mediaTransform
        #if canImport(KSPlayer)
        var playerTypes: [any MediaPlayerProtocol.Type]
        if let audioURL = plan.audioURL {
            let audioRequest = RoomPlaybackResolver.audioRequestOptions(
                for: quality, fallbackUserAgent: fallbackUserAgent
            )
            let videoRequest = RoomPlaybackResolver.requestOptions(
                for: quality, fallbackUserAgent: fallbackUserAgent
            )
            (options as? PlayerOptions)?.dualStreamAudio = DualStreamAudioConfiguration(
                url: audioURL, userAgent: audioRequest.userAgent,
                headers: audioRequest.headers, decryption: quality.decryption,
                sharesVideoRequest: mediaTransform == nil
                    && sameRequest(videoRequest, audioRequest)
            )
            // Plain KSOptions is rejected by this player's explicit options error.
            playerTypes = [DualStreamPlayer.self]
        } else {
            (options as? PlayerOptions)?.dualStreamAudio = nil
            if mediaTransform != nil {
                playerTypes = [MediaTransformPlayer.self]
            } else {
                // 播放引擎设置:MPV 走原计划,VLC/系统优先、原计划兜底。
                switch PlayerSettingModel().playerKernel {
                case .ksplayer:
                    playerTypes = plan.playerKinds.map(playerType(for:))
                    // FLV/DASH lines are undecodable by the AVPlayer-backed
                    // engines; route them to VLC automatically instead of
                    // failing with -11850 until the user finds the switch.
                    if plan.streamFormat == .flv || plan.streamFormat == .dash {
                        playerTypes = [KSVLCPlayer.self] + playerTypes
                    } else {
                        // VLC as last fallback: user plugins hand over
                        // HEVC/AV1/separate-rendition streams AVPlayer
                        // plays audio-only (有声音没画面); layer
                        // advances here on failure/audio-only.
                        playerTypes = playerTypes + [KSVLCPlayer.self]
                    }
                case .vlc:
                    playerTypes = [KSVLCPlayer.self] + plan.playerKinds.map(playerType(for:))
                case .system:
                    // 系统引擎优先,但必须留 VLC 兜底:抖音/FC2 的
                    // HEVC/FLV 线系统引擎有声音没画面,没兜底就
                    // 一直黑屏(主人反馈)。失败/无画面才切。
                    playerTypes = [KSAVPlayer.self] + plan.playerKinds.map(playerType(for:))
                        + [KSVLCPlayer.self]
                }
            }
            var seen = Set<String>()
            playerTypes = playerTypes.filter { seen.insert(String(describing: $0)).inserted }
        }
        #else
        let playerTypes = plan.playerKinds.map(playerType(for:))
        #endif
        (options as? PlayerOptions)?.mediaTransform = mediaTransform
        let requestOptions = RoomPlaybackResolver.requestOptions(
            for: quality,
            fallbackUserAgent: fallbackUserAgent
        )

        options.userAgent = requestOptions.userAgent
        // FFmpeg consumes this as an input option when opening the format context.
        // Assignment also clears any prior stream's key when the next quality is unencrypted.
        options.formatContextOptions["decryption_key"] = quality.decryption?.key
        options.avOptions["AVURLAssetHTTPHeaderFieldsKey"] = nil
        options.formatContextOptions["headers"] = nil
        if !requestOptions.headers.isEmpty {
            options.appendHeader(requestOptions.headers)
        }

        let effectiveIsLive: Bool
        switch liveReconnectPolicy {
        case .playerManaged:
            // The composed player must reopen through the transform factory after recovery.
            effectiveIsLive = mediaTransform == nil && plan.isLive
        case .applicationManaged:
            // Some hosts may intentionally rebuild the entire session after an IO failure.
            effectiveIsLive = false
        }

        #if canImport(KSPlayer)
        options.playerTypes = playerTypes
        options.isLive = effectiveIsLive
        #endif

        return KSPlayerAppliedSessionConfiguration(
            plan: plan,
            playerTypes: playerTypes,
            effectiveIsLive: effectiveIsLive
        )
    }

    /// The protocol forbids audio inheriting video credentials, so a combined input is used
    /// only when both requests are already identical (header names compared case-insensitively).
    static func sameRequest(_ video: RoomPlaybackRequestOptions, _ audio: RoomPlaybackRequestOptions) -> Bool {
        func normalized(_ headers: [String: String]) -> [String: String] {
            Dictionary(
                headers.filter { $0.key.caseInsensitiveCompare("User-Agent") != .orderedSame }
                    .map { ($0.key.lowercased(), $0.value) },
                uniquingKeysWith: { first, _ in first }
            )
        }
        return video.userAgent == audio.userAgent && normalized(video.headers) == normalized(audio.headers)
    }

    @MainActor
    private static func playerType(for kind: RoomPlaybackPlayerKind) -> any MediaPlayerProtocol.Type {
        switch kind {
        case .avPlayer:
            KSAVPlayer.self
        case .mePlayer:
            KSMEPlayer.self
        }
    }
}
