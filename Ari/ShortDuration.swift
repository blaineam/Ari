//
//  ShortDuration.swift
//  Ari
//
//  "2m 40s left" — the one formatter, in one place.
//
//  It was a static method on DrawThingsProgress, which is a type inside a gRPC
//  client, and the video pipeline's progress row used it from there. That is
//  three subsystems joined by seven lines of arithmetic about minutes, and it
//  is what stopped the video clean-up UI from being usable anywhere the gRPC
//  client isn't — the Photos editing extension being the case in point.
//

import Foundation

enum ShortDuration {

    /// Seconds as a human would say them, shortest form that stays unambiguous.
    static func text(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(max(1, total))s" }
        let minutes = total / 60
        let remainder = total % 60
        return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
    }
}
