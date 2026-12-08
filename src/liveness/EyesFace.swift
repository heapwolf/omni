// A face from its eyes alone: where a platform's detector finds only the point between the eyes and
// how far apart they are (Android's android.media.FaceDetector), the rest is put where a face's
// proportions put it. The eyes are found; the nose, mouth, chin and sides follow from them, so a face
// turned or tilted reads as a frontal one of the same size.

import Foundation

extension LiveFace {
    /// `midpoint` between the eyes and their `distance` apart, in the recording's pixels.
    static func fromEyes(midpoint m: LivePoint, distance d: Double) -> LiveFace {
        // From the eye line, a face's: the nose's tip about half the eyes' distance down, the mouth about
        // one, the chin near two; its brow about one up; its sides one either way.
        LiveFace(box: LiveRect(left: m.x - d, top: m.y - d, width: 2 * d, height: 2.8 * d),
                 leftEye: LivePoint(x: m.x - d / 2, y: m.y), rightEye: LivePoint(x: m.x + d / 2, y: m.y),
                 nose: LivePoint(x: m.x, y: m.y + 0.55 * d), mouth: LivePoint(x: m.x, y: m.y + 1.1 * d),
                 leftmost: m.x - d, rightmost: m.x + d)
    }
}
