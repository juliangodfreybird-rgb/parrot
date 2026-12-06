import Foundation

extension RouteSegment {
    private enum DecodingKey: String, CodingKey {
        case startIndex, endIndex, typicalSpeedMps, speedLimitMps, roadKind, signalEstimate
        case speedLimitSource, isMajorRoad
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: DecodingKey.self)
        self.init(
            startIndex: try values.decode(Int.self, forKey: .startIndex),
            endIndex: try values.decode(Int.self, forKey: .endIndex),
            typicalSpeedMps: try values.decodeIfPresent(Double.self, forKey: .typicalSpeedMps),
            speedLimitMps: try values.decodeIfPresent(Double.self, forKey: .speedLimitMps),
            roadKind: try values.decodeIfPresent(RoadKind.self, forKey: .roadKind) ?? .unknown,
            signalEstimate: try values.decodeIfPresent(SignalLevel.self, forKey: .signalEstimate),
            speedLimitSource: try values.decodeIfPresent(SpeedLimitSource.self, forKey: .speedLimitSource) ?? .estimated,
            isMajorRoad: try values.decodeIfPresent(Bool.self, forKey: .isMajorRoad) ?? false
        )
    }
}

extension PlannedRoute {
    private enum DecodingKey: String, CodingKey {
        case mode, waypoints, path, segments, distanceMeters, expectedDuration, source, trafficControls
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: DecodingKey.self)
        self.init(
            mode: try values.decode(TravelMode.self, forKey: .mode),
            waypoints: try values.decode([Coordinate].self, forKey: .waypoints),
            path: try values.decode([Coordinate].self, forKey: .path),
            segments: try values.decode([RouteSegment].self, forKey: .segments),
            distanceMeters: try values.decode(Double.self, forKey: .distanceMeters),
            expectedDuration: try values.decode(Double.self, forKey: .expectedDuration),
            source: try values.decode(RouteSource.self, forKey: .source),
            trafficControls: try values.decodeIfPresent([TrafficControl].self, forKey: .trafficControls) ?? []
        )
    }
}

extension MovementSettings {
    private enum DecodingKey: String, CodingKey {
        case repeatMode, gpsWobble, speedPercent, signal
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: DecodingKey.self)
        self.init(
            repeatMode: try values.decode(RepeatMode.self, forKey: .repeatMode),
            gpsWobble: try values.decode(Bool.self, forKey: .gpsWobble),
            speedPercent: try values.decodeIfPresent(Int.self, forKey: .speedPercent) ?? 100,
            signal: try values.decodeIfPresent(SignalSetting.self, forKey: .signal) ?? .auto
        )
    }
}
