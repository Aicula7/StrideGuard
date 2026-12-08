//
//  GaitV2Parser.swift
//  StrideGuard App
//
//  Created by Ali Qatari on 11/08/2026.
//

import Foundation

// MARK: - Protocol Constants & Magic
enum GaitV2 {
    static let magic: UInt16 = 0x5347 // "SG"
    static let version: UInt8 = 2
    
    enum Kind: UInt8 {
        case raw = 1
        case contact = 2
        case baseline = 3
        case status = 4
        case timing = 5
        case hardLanding = 6
        case suddenRoll = 7
        case ack = 8
    }
}

// MARK: - Decoded Swift Event Models
struct DecodedV2Raw {
    let timestampMs: UInt32
    let ax: Double // in g
    let ay: Double
    let az: Double
    let gx: Double // in deg/s
    let gy: Double
    let gz: Double
}

struct DecodedV2Contact {
    let timestampMs: UInt32
    let strideMs: UInt16
    let peakG: Double
    let rollDps: UInt16
    let rollAngleDeg: Double
    let isCalibrated: Bool
    let timingOutliers: UInt8
}

struct DecodedV2Alert: Identifiable {
    let id = UUID()
    let timestampMs: UInt32
    let kind: GaitV2.Kind
    let bootSession: UInt32
    let sequence: UInt32
    let primary: UInt16
    let secondary: Int16
    
    var title: String {
        switch kind {
        case .timing: return "Timing Deviation (1 Pulse)"
        case .hardLanding: return "Hard Landing (2 Pulses)"
        case .suddenRoll: return "Suspected Sudden Roll (3 Pulses)"
        default: return "Alert"
        }
    }
}

// MARK: - 20-Byte Packet Decoder
struct GaitV2Parser {
    static func decode(data: Data) -> (kind: GaitV2.Kind, timestamp: UInt32, payload: Any)? {
        guard data.count == 20 else { return nil }
        
        return data.withUnsafeBytes { raw in
            let magic = raw.load(fromByteOffset: 0, as: UInt16.self)
            let version = raw.load(fromByteOffset: 2, as: UInt8.self)
            guard magic == GaitV2.magic, version == GaitV2.version else { return nil }
            
            guard let kind = GaitV2.Kind(rawValue: raw.load(fromByteOffset: 3, as: UInt8.self)) else { return nil }
            let timestampMs = raw.load(fromByteOffset: 4, as: UInt32.self)
            
            // Offset 8 begins Payload union (12 bytes)
            switch kind {
            case .raw:
                let ax = Double(raw.load(fromByteOffset: 8, as: Int16.self)) / 1000.0
                let ay = Double(raw.load(fromByteOffset: 10, as: Int16.self)) / 1000.0
                let az = Double(raw.load(fromByteOffset: 12, as: Int16.self)) / 1000.0
                let gx = Double(raw.load(fromByteOffset: 14, as: Int16.self)) / 10.0
                let gy = Double(raw.load(fromByteOffset: 16, as: Int16.self)) / 10.0
                let gz = Double(raw.load(fromByteOffset: 18, as: Int16.self)) / 10.0
                return (kind, timestampMs, DecodedV2Raw(timestampMs: timestampMs, ax: ax, ay: ay, az: az, gx: gx, gy: gy, gz: gz))
                
            case .contact:
                let strideMs = raw.load(fromByteOffset: 8, as: UInt16.self)
                let peakCentiG = raw.load(fromByteOffset: 10, as: UInt16.self)
                let rollDps = raw.load(fromByteOffset: 12, as: UInt16.self)
                let rollDeciDeg = raw.load(fromByteOffset: 14, as: Int16.self)
                let flags = raw.load(fromByteOffset: 16, as: UInt16.self)
                let timingWindow = raw.load(fromByteOffset: 19, as: UInt8.self)
                
                return (kind, timestampMs, DecodedV2Contact(
                    timestampMs: timestampMs,
                    strideMs: strideMs,
                    peakG: Double(peakCentiG) / 100.0,
                    rollDps: rollDps,
                    rollAngleDeg: Double(rollDeciDeg) / 10.0,
                    isCalibrated: (flags & 64) != 0,
                    timingOutliers: (timingWindow >> 4)
                ))
                
            case .timing, .hardLanding, .suddenRoll:
                let bootSession = raw.load(fromByteOffset: 8, as: UInt32.self)
                let sequence = raw.load(fromByteOffset: 12, as: UInt32.self)
                let primary = raw.load(fromByteOffset: 16, as: UInt16.self)
                let secondary = raw.load(fromByteOffset: 18, as: Int16.self)
                
                return (kind, timestampMs, DecodedV2Alert(
                    timestampMs: timestampMs,
                    kind: kind,
                    bootSession: bootSession,
                    sequence: sequence,
                    primary: primary,
                    secondary: secondary
                ))
                
            default:
                return (kind, timestampMs, ())
            }
        }
    }
}

