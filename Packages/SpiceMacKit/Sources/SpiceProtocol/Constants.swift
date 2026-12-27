// Values from the spice-protocol headers (spice/protocol.h, spice/enums.h), BSD-3-Clause,
// Copyright (C) 2009-2013 Red Hat, Inc. See THIRD_PARTY_NOTICES.md.

public enum ChannelType: UInt8, Sendable {
    case main = 1, display, inputs, cursor, playback, record, tunnel, smartcard, usbredir, port, webdav
}

public enum LinkError: UInt32, Sendable {
    case ok = 0, error, invalidMagic, invalidData, versionMismatch, needSecured, needUnsecured
    case permissionDenied, badConnectionID, channelNotAvailable
}

public enum CommonCapability: Int, Sendable {
    case authSelection = 0, authSpice, authSASL, miniHeader
}

public enum MainCapability: Int, Sendable {
    case semiSeamlessMigrate = 0, nameAndUUID, agentConnectedTokens, seamlessMigrate
}

public enum DisplayCapability: Int, Sendable {
    case sizedStream = 0, monitorsConfig, composite, a8Surface, streamReport, lz4Compression
    case preferredCompression, glScanout, multiCodec, codecMJPEG, codecVP8, codecH264
    case preferredVideoCodec, codecVP9, codecH265, glScanout2
}

public enum ImageCompression: UInt8, Sendable {
    case off = 1, autoGLZ, autoLZ, quic, glz, lz, lz4
}

/// Messages sent by the server.
public enum ServerMessage {
    public enum Common: UInt16 {
        case migrate = 1, migrateData, setAck, ping, waitForChannels, disconnecting, notify, list
    }

    public enum Main: UInt16 {
        case migrateBegin = 101, migrateCancel, initialize, channelsList, mouseMode, multiMediaTime
        case agentConnected, agentDisconnected, agentData, agentToken, migrateSwitchHost, migrateEnd
        case name, uuid, agentConnectedTokens
    }

    public enum Display: UInt16 {
        case mode = 101, mark, reset, copyBits, invalidateList, invalidateAllPixmaps
        case invalidatePalette, invalidateAllPalettes
        case streamCreate = 122, streamData, streamClip, streamDestroy, streamDestroyAll
        case drawFill = 302, drawOpaque, drawCopy, drawBlend, drawBlackness, drawWhiteness
        case drawInvers, drawRop3, drawStroke, drawText, drawTransparent, drawAlphaBlend
        case surfaceCreate, surfaceDestroy, streamDataSized, monitorsConfig, drawComposite
        case streamActivateReport, glScanoutUnix, glDraw, qualityIndicator, glScanout2Unix
    }

    public enum Inputs: UInt16 {
        case initialize = 101, keyModifiers
        case mouseMotionAck = 111
    }

    public enum Cursor: UInt16 {
        case initialize = 101, reset, set, move, hide, trail, invalidateOne, invalidateAll
    }

    public enum USB: UInt16 {
        case data = 101
    }
}

/// Messages sent by the client.
public enum ClientMessage {
    public enum Common {
        public static let ackSync: UInt16 = 1
        public static let ack: UInt16 = 2
        public static let pong: UInt16 = 3
        public static let disconnecting: UInt16 = 6
    }

    public enum Main {
        public static let attachChannels: UInt16 = 104
        public static let mouseModeRequest: UInt16 = 105
        public static let agentStart: UInt16 = 106
        public static let agentData: UInt16 = 107
    }

    public enum Display {
        public static let initialize: UInt16 = 101
        public static let streamReport: UInt16 = 102
        public static let preferredCompression: UInt16 = 103
        public static let preferredVideoCodecs: UInt16 = 105
    }

    public enum Inputs {
        public static let keyDown: UInt16 = 101
        public static let keyUp: UInt16 = 102
        public static let keyModifiers: UInt16 = 103
        public static let mouseMotion: UInt16 = 111
        public static let mousePosition: UInt16 = 112
        public static let mousePress: UInt16 = 113
        public static let mouseRelease: UInt16 = 114
    }

    public enum USB {
        public static let data: UInt16 = 101
    }
}

public struct MouseMode: OptionSet, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    /// Relative motion: the guest owns the pointer.
    public static let server = MouseMode(rawValue: 1)
    /// Absolute position: the client owns the pointer.
    public static let client = MouseMode(rawValue: 2)
}

public enum MouseButton: UInt8, Sendable {
    case left = 1, middle, right, wheelUp, wheelDown, side, extra

    /// Bit in the button state mask.
    public var mask: UInt16 { 1 << (UInt16(rawValue) - 1) }
}

public struct KeyboardLocks: OptionSet, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let scrollLock = KeyboardLocks(rawValue: 1)
    public static let numLock = KeyboardLocks(rawValue: 2)
    public static let capsLock = KeyboardLocks(rawValue: 4)
}
