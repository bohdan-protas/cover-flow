import SwiftUI
import Observation

private enum DeafultCarouselConfig {
    enum Layout {
        /// The maximum number of cards rendered on either side of the center.
        /// This is a performance optimization. A value of 8 means a maximum of 17 cards
        /// are kept in memory/rendered at once (8 left, 1 center, 8 right), regardless of total items.
        static let maxVisibleIndex: Int = 8
        
        /// The baseline horizontal distance (in points) between cards when they are resting
        /// in the background stack. Lower values compress the deck; higher values spread it out.
        static let tightSpacing: CGFloat = 105
        
        /// The extra physical breathing room (in points) injected specifically around the
        /// active center card. This pushes the side stacks outward so the center card
        /// doesn't clip through them while rotating.
        static let centerGap: CGFloat = 10
        
        /// The absolute maximum 3D angle (in degrees) a card reaches.
        /// This peak occurs exactly as a card transitions out of the center and into the side stack.
        static let cardPeakRotation: Double = 55
        
        /// The resting size of the background cards (e.g., 0.85 means background cards
        /// are shrunk to 85% of the center card's true size).
        static let cardScale: CGFloat = 0.85
        
        /// The vertical distance (in points) between the physical bottom of the card
        /// and the top edge of its generated reflection.
        static let cardReflectionGap: CGFloat = 0.5
        
        /// The intensity of the gradient mask applied to the reflection.
        /// Higher values cause the reflection to fade into nothingness much faster/shorter.
        static let cardReflectionFade: CGFloat = 4.0
        
        /// The overall starting opacity of the reflection.
        /// 1.0 creates a perfect mirror image, while 0.8 dims it slightly for a polished look.
        static let cardReflectionDim: CGFloat = 0.8
        
        /// Controls how fast the active card physically moves out of the way horizontally.
        /// Uses an Ease-Out curve. A higher power forces the card to clear the gap instantly
        /// at the start of a swipe, preventing visual clipping.
        static let gapCurvePower: Double = 4.0
        
        /// Controls how sharply the active card folds as it leaves the center.
        /// Uses an Ease-Out curve. Kept slightly lower than `gapCurvePower` to mimic
        /// air resistance (the card moves horizontally slightly faster than it twists).
        static let rotationCurvePower: Double = 3.0
        
        /// Controls the "infinite deck" look of the background cards.
        /// Uses exponential decay. 0.1 makes the cards stretch far into the background,
        /// while 0.8 makes them flatten out almost immediately behind the first card.
        static let fanningDecayRate: Double = 0.35
        
        /// Controls the visual "pop" effect of the active card's scale.
        /// Uses an Ease-In curve. A higher power forces the active card to stay at 100% size
        /// for a fraction of a second longer as you swipe, delaying the shrink.
        static let scaleCurvePower: Double = 2.0
    }
    
    enum Gesture {
        /// Determines how aggressively the carousel "coasts" after the user lifts their finger.
        /// This is multiplied by the drag's release velocity to calculate a predicted landing slot.
        /// - Higher values: A light flick will send the carousel flying across many cards.
        /// - Lower values: The carousel feels heavier and stops sooner after a flick.
        static let swipeProjectionMultiplier: CGFloat = 0.5
    }
    
    enum Physics {
        /// The mathematical "stiffness" or pulling force of the custom spring engine.
        /// This dictates how aggressively the card wants to snap into its target position.
        /// - Higher values: The card snaps into place very quickly (feels tight/responsive).
        /// - Lower values: The card slowly drifts into place (feels sluggish/floaty).
        static let springTension: CGFloat = 80.0
        
        /// The "drag" or air resistance applied to the custom spring engine.
        /// This acts as the brakes, determining how much the card bounces when it reaches its target.
        /// - Higher values: The card comes to a dead stop with zero bounce (over-damped).
        /// - Lower values: The card wobbles and bounces back and forth before settling (under-damped).
        static let springFriction: CGFloat = 20.0
        
        /// The ultra-fine precision limit that tells the rendering engine when to safely shut down.
        /// Because mathematical springs technically never reach exactly 0.0, we must force them to stop
        /// once the remaining distance and velocity fall below this microscopic threshold.
        /// This saves massive amounts of battery and CPU by stopping unnecessary frame renders.
        static let stopThreshold: CGFloat = 0.001
    }
}

public struct ReflectionConfig {
    var gap:  CGFloat = DeafultCarouselConfig.Layout.cardReflectionGap
    var fade: CGFloat = DeafultCarouselConfig.Layout.cardReflectionFade
    var dim:  CGFloat = DeafultCarouselConfig.Layout.cardReflectionDim
}

public enum Reflection {
    case reflection(ReflectionConfig)
    case none
}

public struct CarouselConfig {
    var tightSpacing: CGFloat = DeafultCarouselConfig.Layout.tightSpacing
    var centerGap: CGFloat = DeafultCarouselConfig.Layout.centerGap
    var cardPeakRotation: CGFloat = DeafultCarouselConfig.Layout.cardPeakRotation
}

private final class DisplayLinkProxy: NSObject {
    var onFrame: ((CFTimeInterval) -> Void)?
    @objc func tick(link: CADisplayLink) {
        onFrame?(link.targetTimestamp)
    }
}

struct CardLayout {
    let zIndex: Double
    let offset: CGFloat
    let rotation: Double
    let scale: CGFloat
}

@Observable
final class CarouselViewModel {
    var scrollPosition: CGFloat = 0
    
    @ObservationIgnored private var totalItems: Int = 1_000
    @ObservationIgnored private var scrollPositionAtDragStart: CGFloat = 0
    @ObservationIgnored private var isDragging: Bool = false
    @ObservationIgnored private var velocity: CGFloat = 0
    @ObservationIgnored private var targetScrollPosition: CGFloat = 0
    @ObservationIgnored private nonisolated(unsafe) var displayLink: CADisplayLink?
    @ObservationIgnored private var displayLinkProxy: DisplayLinkProxy = DisplayLinkProxy()
    @ObservationIgnored private var lastFrameTime: CFTimeInterval = 0
    
    @ObservationIgnored
    var swipeDistance: CGFloat {
        DeafultCarouselConfig.Layout.tightSpacing + DeafultCarouselConfig.Layout.centerGap
    }
    
    var visibleRange: ClosedRange<Int> {
        let currentIndex = Int(scrollPosition.rounded(.down))
        let start = max(0, currentIndex - DeafultCarouselConfig.Layout.maxVisibleIndex)
        let end = min(totalItems - 1, currentIndex + DeafultCarouselConfig.Layout.maxVisibleIndex)
        return start...end
    }
    
    init(totalItems: Int, startIndex: Int = 0) {
        self.totalItems = totalItems
        let clampedStart = max(0, min(startIndex, Int(totalItems - 1)))
        
        self.scrollPosition = CGFloat(clampedStart)
        self.targetScrollPosition = CGFloat(clampedStart)
        
        displayLinkProxy.onFrame = { [weak self] timestamp in
            self?.onFrame(timestamp: timestamp)
        }
    }
    
    deinit {
        displayLink?.invalidate()
    }
    
    private func startSwipeEngine() {
        if displayLink != nil { return }
        lastFrameTime = 0
        
        let link = CADisplayLink(
            target: displayLinkProxy,
            selector: #selector(DisplayLinkProxy.tick(link:))
        )
        link.preferredFrameRateRange = .init(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }
    
    private func stopSwipeEngine() {
        displayLink?.invalidate()
        displayLink = nil
    }
    
    private func onFrame(timestamp: CFTimeInterval) {
        if isDragging { return }
        
        let diff: CGFloat = lastFrameTime == 0 ? 1.0 / 120.0 : (timestamp - lastFrameTime)
        let deltaTime: CGFloat = min(diff, 1.0 / 30.0)
        
        lastFrameTime = timestamp
        
        let displacement = scrollPosition - targetScrollPosition
        
        let springForce = -DeafultCarouselConfig.Physics.springTension * displacement
        let dampingForce = -DeafultCarouselConfig.Physics.springFriction * velocity
        let acceleration = springForce + dampingForce
        
        velocity += acceleration * deltaTime
        scrollPosition += velocity * deltaTime
        
        if abs(displacement) < DeafultCarouselConfig.Physics.stopThreshold &&
            abs(velocity) < DeafultCarouselConfig.Physics.stopThreshold {
            scrollPosition = targetScrollPosition
            velocity = 0
            stopSwipeEngine()
        }
    }
    
    func layout(carouselConfig: CarouselConfig, for index: Int) -> CardLayout {
        // --- The Spatial Translator (Camera-Relative Indexing) ---
        // Converts the static, absolute position of a card in the array into a dynamic,
        // continuous distance from the center of the user's screen. This single line
        // acts as the mathematical anchor for all 3D Cover Flow physics, allowing
        // scales, offsets, and rotations to be calculated symmetrically.
        //
        // 1. The Absolute vs. Continuous Input:
        //    - `index`: The hardcoded, physical slot of the card in your list (0, 1, 2, 3...).
        //      This number is an integer and never changes.
        //    - `scrollPosition`: The exact, sub-pixel location of the user's "camera".
        //      Because it tracks a drag gesture and physics spring, it is a continuous
        //      floating-point number (e.g., 1.0, 1.25, 1.8).
        //
        // 2. The Translation Math (Origin Shifting):
        //    - By subtracting the `scrollPosition` from the `index`, we effectively
        //      move the "zero point" (the origin) of our math from the beginning of the
        //      list directly to wherever the camera is currently looking.
        //    - A result of `0.0` means the card is dead center on the screen.
        //    - A Negative result means the card is physically to the left of the center.
        //    - A Positive result means the card is physically to the right of the center.
        //
        // 3. Numeric Example (Resting State):
        //    - Assume the user is looking exactly at Card 2 (`scrollPosition = 2.0`).
        //    - Calculating Card 0: (0 - 2.0) = -2.0  -> (Two slots to the left)
        //    - Calculating Card 1: (1 - 2.0) = -1.0  -> (One slot to the left)
        //    - Calculating Card 2: (2 - 2.0) =  0.0  -> (Dead center, active card)
        //    - Calculating Card 3: (3 - 2.0) = +1.0  -> (One slot to the right)
        //
        // 4. Numeric Example (Mid-Swipe State):
        //    - Assume the user is currently dragging between Card 1 and Card 2.
        //      The physics engine reports `scrollPosition = 1.25` (25% of the way to Card 2).
        //    - Calculating Card 1: (1 - 1.25) = -0.25 -> (Card 1 is pushed slightly left of center)
        //    - Calculating Card 2: (2 - 1.25) = +0.75 -> (Card 2 is 75% of a slot away on the right)
        //    - This fractional math perfectly drives the exact percentage of the card's
        //      rotation and scale as it smoothly slides across the screen!
        let relativeIndex = CGFloat(index) - scrollPosition
        // --- The Absolute Magnitude (Symmetrical Depth) ---
        // Converts the directional position of a card into a pure distance measurement
        // from the camera center. This guarantees that visual physics (like scaling down,
        // z-indexing, or fading out) happen identically on both the left and right sides
        // of the screen.
        //
        // 1. The Directional Problem:
        //    - The `relativeIndex` tells us exactly where a card is, but it includes a
        //      direction (negative for left, positive for right).
        //    - If we try to shrink a card's scale based on a multiplier of `-2.0`, the
        //      math might invert or break, causing the left side of your Cover Flow to
        //      look completely different from the right side.
        //
        // 2. The Absolute Solution:
        //    - `abs()` (Absolute Value) is a math function that strips away the positive
        //      or negative sign, leaving only the raw magnitude.
        //    - It answers the simple question: "How many slots away is this card from
        //      the center, completely ignoring which side it is on?"
        //
        // 3. Numeric Example:
        //    - A card two slots to the left (`relativeIndex = -2.0`) becomes `depth = 2.0`.
        //    - A card two slots to the right (`relativeIndex = +2.0`) becomes `depth = 2.0`.
        //    - Because both cards now share the exact same `depth` of 2.0, when you apply
        //      your `scale` or `zIndex` math later, both cards will shrink and stack by
        //      the exact same amount, creating a perfectly mirrored, symmetrical 3D illusion!
        let depth = abs(relativeIndex)
        
        // --- The Branchless Sign Extractor (Directional Vector) ---
        // Extracts the physical left/right direction of the card using a highly optimized,
        // hardware-level math function. This provides a clean +1.0 or -1.0 multiplier
        // to push cards away from the center gap later in the layout.
        //
        // 1. The Branching Problem:
        //    - Normally, developers write this as: `relativeIndex >= 0 ? 1.0 : -1.0`.
        //    - This ternary operator creates a "branch" in the code. The CPU has to
        //      guess which path to take (Branch Prediction). If it guesses wrong, it
        //      has to throw away its work and start over, which costs precious fractions
        //      of a millisecond when running a 120fps physics engine.
        //
        // 2. The Hardware Solution (`copysign`):
        //    - `copysign` does not use `if/else` logic. It is a pure memory-level operation.
        //    - It literally looks at the binary memory of the second number (`relativeIndex`),
        //      steals the 1st bit (the "+" or "-" sign bit), and pastes it onto the
        //      first number (`1.0`). Because there is no "decision" being made, it runs
        //      at the absolute maximum speed the processor allows.
        //
        // 3. Numeric Example:
        //    - A card sliding on the right (`relativeIndex = 1.25`): Steals the `+`,
        //      pastes it to 1.0. Result = `1.0`.
        //    - A card sliding on the left (`relativeIndex = -3.4`): Steals the `-`,
        //      pastes it to 1.0. Result = `-1.0`.
        //    - The active center card (`relativeIndex = 0.0`): Because standard zero is
        //      stored as a positive number in computer memory, it steals the `+`. Result = `1.0`.
        let direction = copysign(1.0, relativeIndex)
        
        // --- The Layer Hierarchy (Discrete Z-Index) ---
        // Converts the continuous, floating-point scroll position into a strict,
        // step-by-step stacking order. This ensures the center card is always drawn
        // on top, and guarantees that layers only swap positions exactly halfway
        // through a swipe to prevent visual clipping.
        //
        // 1. The Snap to Grid (`.rounded()`):
        //    - Because `relativeIndex` is continuous (e.g., 0.4, 0.5, 0.6), using it directly
        //      for zIndex would cause the rendering engine to get confused about which
        //      card is on top during a swipe.
        //    - `.rounded()` forces the number to snap to the nearest whole integer.
        //    - If you drag 49% of the way (`0.49`), it rounds to `0`. The current card stays on top.
        //    - The exact millisecond you hit 50% (`0.50`), it rounds to `1`. The incoming card
        //      instantly takes over as the top layer while the gap is wide open!
        //
        // 2. The Symmetrical Penalty (`abs()`):
        //    - Just like calculating scale or rotation, we do not care if a card is to the
        //      left (-2) or the right (+2). We only care that it is "2 slots away."
        //    - `abs()` strips the negative sign so both sides of the screen share the exact
        //      same depth penalty.
        //
        // 3. The Inverted Stacking Order (`Double(totalItems) - ...`):
        //    - In SwiftUI, higher `zIndex` values are drawn on top of lower ones.
        //    - By starting with the maximum possible number (`totalItems`) and subtracting
        //      the card's distance from the center, we create a perfect pyramid.
        //
        // 4. Numeric Example:
        //    - Assume your carousel has 100 total cards (`totalItems = 100.0`).
        //    - The Center Card (`relativeIndex = 0.0`): 100.0 - abs(0) = 100.0 (Absolute Top)
        //    - The Right Card (`relativeIndex = 1.0`): 100.0 - abs(1) = 99.0 (Tucked behind)
        //    - The Left Card (`relativeIndex = -1.0`): 100.0 - abs(-1) = 99.0 (Tucked behind)
        //    - A background card (`relativeIndex = 4.0`): 100.0 - abs(4) = 96.0 (Deep back)
        let zIndex = Double(totalItems) - abs(relativeIndex.rounded())
        
        // --- The Phase Boundary (Depth Clamping) ---
        // Creates a strict ceiling for the depth calculation, separating the 3D physics
        // into two distinct phases: the active transition (0.0 to 1.0) and the resting
        // background stack (anything beyond 1.0).
        //
        // 1. The Infinite Math Problem:
        //    - Raw `depth` grows infinitely. A card 5 slots away has a depth of 5.0.
        //    - If we calculated our primary 3D rotation and gap offsets using raw depth,
        //      Card 5 would rotate 5 times further than Card 1, spinning wildly out of
        //      control and flying completely off the screen.
        //
        // 2. The Hard Ceiling (`min`):
        //    - `min(1.0, depth)` is a mathematical gatekeeper. It simply asks: "Which
        //      number is smaller: 1.0, or the card's actual depth?"
        //    - This acts as a physical wall. It allows the fractional depth to pass
        //      through perfectly intact while the card is sliding out of the center,
        //      but completely freezes the value the exact millisecond it hits slot 1.
        //
        // 3. Numeric Example:
        //    - The Center Card (`depth = 0.0`): min(1.0, 0.0) = 0.0.
        //    - Mid-Swipe Card (`depth = 0.5`): min(1.0, 0.5) = 0.5 (Passes through normally).
        //    - First Side Card (`depth = 1.0`): min(1.0, 1.0) = 1.0 (Hits the wall).
        //    - Card 5 in the back (`depth = 5.0`): min(1.0, 5.0) = 1.0 (Locked at the wall).
        //
        // 4. The Visual Result:
        //    - Because every single card deep in the background shares the exact same
        //      `clampedDepth` of 1.0, the aggressive "gap clear-out" and "peak rotation"
        //      curves safely stop advancing. This prevents the physics from breaking and
        //      perfectly prepares the background stack for the organic fanning effect!
        let clampedDepth = min(1.0, depth)
        // --- The Phase Isolator (Excess Depth) ---
        // Isolates the portion of the distance that exists strictly outside the active
        // center transition. This acts as the mathematical engine for the background
        // cards, allowing them to gently fan out over time while completely ignoring
        // the aggressive folding physics of the center card.
        //
        // 1. The Subtraction (`depth - 1.0`):
        //    - By subtracting 1.0 from the card's total distance, we are effectively
        //      creating a second "zero point" that begins right after the first side slot.
        //    - This ensures that the continuous, organic fanning math only begins
        //      *after* the card has safely cleared the center gap.
        //
        // 2. The Negative Trap (`max(0.0, ...)`):
        //    - If the user is currently looking at the center card (`depth = 0.0`), the
        //      subtraction results in `-1.0`.
        //    - If we fed `-1.0` into the exponential fanning decay later in the code,
        //      the active center card would start mathematically rotating backwards!
        //    - `max(0.0, ...)` acts as a physical floor. It asks: "Which is bigger: 0.0
        //      or your new number?" It catches all negative numbers and crushes them
        //      to exactly `0.0`, safely disabling the fanning effect for active cards.
        //
        // 3. Numeric Example:
        //    - The Center Card (`depth = 0.0`): max(0.0, -1.0) = 0.0 (Ignores fanning).
        //    - Mid-Swipe Card (`depth = 0.5`): max(0.0, -0.5) = 0.0 (Ignores fanning).
        //    - First Side Card (`depth = 1.0`): max(0.0,  0.0) = 0.0 (Perfectly aligned).
        //    - Card 2 in the back (`depth = 2.0`): max(0.0, 1.0) = 1.0 (Begins fanning).
        //    - Card 5 in the back (`depth = 5.0`): max(0.0, 4.0) = 4.0 (Deeply fanned).
        let excessDepth = max(0.0, depth - 1.0)
        
        // --- The Evasive Maneuver (Ease-Out Gap Curve) ---
        // Converts a slow, linear thumb swipe into lightning-fast, non-linear physical
        // movement. This specific math curve is the "magic" that prevents the large cards
        // from clipping through each other during the 3D layer swap.
        //
        // 1. The Math Breakdown (`1.0 - pow(1.0 - x, n)`):
        //    - This exact formula is the industry standard for an "Ease-Out" curve.
        //    - If we used raw linear math (`gapProgress = clampedDepth`), the card would
        //      move at a boring, constant speed.
        //    - By inverting the number, raising it to a high power, and inverting it back,
        //      we force the card to explode out of the center at maximum velocity, and
        //      then smoothly "hit the brakes" as it safely slides into its final slot.
        //
        // 2. The Core Problem (The 50% Death Trap):
        //    - Recall the `zIndex` logic: the physical layers swap exactly halfway
        //      through a swipe (`0.5`).
        //    - If movement was linear, at `0.5` the outgoing and incoming cards would
        //      still be occupying the same physical space. Swapping the Z-Index while
        //      cards are touching creates a violent, glitchy visual "pop."
        //
        // 3. Numeric Example (Assuming gapCurvePower = 4.0):
        //    - Early Swipe (`clampedDepth = 0.25`):
        //      1.0 - pow(0.75, 4) = 0.68.
        //      (The user barely moved their thumb, but the card has already cleared 68% of the gap!)
        //    - The Danger Zone (`clampedDepth = 0.50`):
        //      1.0 - pow(0.5, 4) = 0.9375.
        //      (At the exact millisecond the Z-Index swaps, the card has already moved 93.7%
        //      out of the way. The layers swap over completely empty air, making it flawless.)
        //    - Finished (`clampedDepth = 1.0`):
        //      1.0 - pow(0.0, 4) = 1.0.
        //      (The card gently lands at exactly 100% of its final distance.)
        let gapProgress = 1.0 - pow(1.0 - clampedDepth, DeafultCarouselConfig.Layout.gapCurvePower)
        // --- The Structural Foundation (Base Stacking Offset) ---
        // Calculates the raw, unmodified physical position of the card as if the
        // carousel were just a standard, flat list. This serves as the underlying
        // baseline skeleton before the complex 3D gaps and rotations are applied.
        //
        // 1. The Linear Map (Index to Pixels):
        //    - `relativeIndex` tells us exactly how many slots away a card is (e.g., -2.0, 1.5).
        //    - `tightSpacing` is the physical pixel distance you want between cards when
        //      they are heavily overlapping deep in the background stack (e.g., 55 points).
        //    - By simply multiplying them, we map a mathematical index into physical
        //      screen coordinates.
        //
        // 2. The Baseline Canvas:
        //    - Why do we calculate this separately from the `gapOffset`? Because this
        //      variable represents the "resting state" of the deck.
        //    - If we turned off all the 3D fanning and gap physics, `stackOffset` guarantees
        //      that the cards would still be perfectly spaced out in a tight, overlapping row.
        //    - Later, the dynamic `gapOffset` is simply added *on top* of this solid foundation
        //      to push the active card out of the pack.
        //
        // 3. Numeric Example (Assuming tightSpacing = 55.0):
        //    - The Center Card (`relativeIndex = 0.0`): 0.0 * 55.0 = 0.0 (Dead center of screen).
        //    - Card 1 on the Right (`relativeIndex = 1.0`): 1.0 * 55.0 = +55.0 (55 pts to the right).
        //    - Card 2 on the Left (`relativeIndex = -2.0`): -2.0 * 55.0 = -110.0 (110 pts to the left).
        //    - Mid-Swipe Card (`relativeIndex = 0.5`): 0.5 * 55.0 = +27.5 (Perfectly halfway between slots).
        let stackOffset = relativeIndex * carouselConfig.tightSpacing
        // --- The Physical Displacement (Dynamic Gap Offset) ---
        // Converts the abstract, mathematical easing curve into actual physical pixels on
        // the screen. This is the engine that actually pushes the cards horizontally to
        // create the wide "breathing room" required for the 3D rotation to happen cleanly.
        //
        // 1. The Components:
        //    - `direction` (+1.0 or -1.0): Determines which way the card should slide.
        //      Without this, all cards would mistakenly slide to the right!
        //    - `gapProgress` (0.0 to 1.0): The non-linear "Ease-Out" percentage we
        //      calculated in the previous step.
        //    - `centerGap` (e.g., 80.0): The absolute maximum width of the gap in points.
        //
        // 2. The Multiplication Math:
        //    - By multiplying the total desired gap (`80.0`) by the current progress
        //      (`0.5`), we get the exact number of pixels the card needs to move (`40.0`).
        //    - We then multiply by the direction to push it either left (`-40.0`) or
        //      right (`+40.0`).
        //    - This value is completely independent of the baseline `stackOffset`. It acts
        //      as a temporary "bonus" distance that only exists while the card is
        //      escaping the center of the screen.
        //
        // 3. Numeric Example (Assuming centerGap = 80.0):
        //    - The Center Card (`gapProgress = 0.0`):
        //      1.0 * 0.0 * 80.0 = 0.0 (No bonus offset, sits perfectly center).
        //    - Early Swipe Left (`gapProgress = 0.68`, `direction = -1.0`):
        //      -1.0 * 0.68 * 80.0 = -54.4 (Card is shoved 54.4 points to the left).
        //    - Finished Side Card (`gapProgress = 1.0`, `direction = 1.0`):
        //      1.0 * 1.0 * 80.0 = +80.0 (Pushed exactly 80 points to the right).
        let gapOffset = direction * gapProgress * carouselConfig.centerGap
        // --- The Final Composite (Absolute Output) ---
        // Merges the baseline linear structure with the dynamic 3D physics to produce
        // the final, absolute physical location of the card on the screen.
        //
        // 1. The Additive Nature:
        //    - By keeping the calculations strictly separated, we ensure that the logic
        //      remains clean and predictable.
        //    - `stackOffset` calculates where the card *should* be based on its index.
        //    - `gapOffset` calculates how far it *must move* to clear the active center space.
        //    - Adding them together creates the final visual state.
        //
        // 2. Numeric Example (Assuming tightSpacing = 55.0, centerGap = 80.0):
        //    - The Center Card (Index 0):
        //      0.0 (stackOffset) + 0.0 (gapOffset) = 0.0 (Sits perfectly center).
        //    - The Left Card (Index -1):
        //      -55.0 (stackOffset) + -80.0 (gapOffset) = -135.0 (Pushed deep left).
        //    - A Background Card (Index 4):
        //      220.0 (stackOffset) + 80.0 (gapOffset) = +300.0 (Pushed deep right).
        let finalOffset = stackOffset + gapOffset
        
        // --- The Rapid Fold (Ease-Out Rotation Progress) ---
        // Converts the linear, straight-line distance of the swipe into a rapid,
        // non-linear rotation percentage. This guarantees that the active card twists
        // out of the way almost instantly, showing its thin edge to the camera so it
        // doesn't block the incoming card.
        //
        // 1. The Math Breakdown (`1.0 - pow(1.0 - x, n)`):
        //    - Just like the `gapProgress` curve, this is a mathematical "Ease-Out".
        //    - If we used linear math (`rotationProgress = clampedDepth`), the card would
        //      slowly and steadily turn. For the first half of the swipe, it would still
        //      be facing mostly forward, acting like a giant wall blocking your view.
        //    - By wrapping it in this inverted power function, we force the card to
        //      accelerate its rotation right at the beginning of the swipe, and then
        //      smoothly decelerate as it settles into its final angle.
        //
        // 2. The Power Curve Difference:
        //    - Notice that your config uses a power of `4.0` for the gap, but a power
        //      of `3.0` for this rotation.
        //    - This slight difference is a brilliant UI trick: it means the card moves
        //      horizontally *slightly* faster than it rotates. This perfectly mimics
        //      real-world air resistance on a flat piece of cardboard!
        //
        // 3. Numeric Example (Assuming rotationCurvePower = 3.0):
        //    - The Center Card (`clampedDepth = 0.0`):
        //      1.0 - pow(1.0, 3) = 0.0 (0% rotated, perfectly flat to the camera).
        //    - Early Swipe (`clampedDepth = 0.33`):
        //      1.0 - pow(0.67, 3) = 0.70.
        //      (The user has only moved their thumb 33% of a slot, but the card has
        //      already completed 70% of its total rotation! It is instantly out of the way.)
        //    - First Side Card (`clampedDepth = 1.0`):
        //      1.0 - pow(0.0, 3) = 1.0 (100% of the initial phase rotation is complete).
        let rotationProgress = 1.0 - pow(1.0 - clampedDepth, DeafultCarouselConfig.Layout.rotationCurvePower)
        // --- The Peak Amplitude (Base Rotation Magnitude) ---
        // Converts the mathematical percentage of the swipe into an actual physical
        // angle measured in degrees. This establishes the baseline twist for the card
        // before any background fanning physics are applied.
        //
        // 1. The Proportional Mapping:
        //    - `rotationProgress` is a clean fractional percentage from 0.0 (unrotated)
        //      to 1.0 (fully rotated).
        //    - `cardPeakRotation` is your absolute maximum target angle (e.g., 55.0 degrees).
        //    - Multiplying them together perfectly maps the smooth physics curve we
        //      just calculated into raw geometric rotation.
        //
        // 2. Why "Initial"? (The Two-Phase Architecture):
        //    - We call this `initialRotation` because this number is only 100% accurate
        //      for the *first* card next to the center (depth = 1.0).
        //    - For cards deeper in the background stack (depth 2, 3, 4), this "initial"
        //      value serves merely as the starting point. In the very next step, we will
        //      use exponential decay to mathematically shrink this number, creating the
        //      infinite fanning effect.
        //
        // 3. Numeric Example (Assuming cardPeakRotation = 55.0):
        //    - The Center Card (`rotationProgress = 0.0`):
        //      0.0 * 55.0 = 0.0° (Perfectly flat, facing the user).
        //    - Mid-Swipe Card (`rotationProgress = 0.70`):
        //      0.70 * 55.0 = 38.5° (Card is actively twisting as it slides out).
        //    - First Side Card (`rotationProgress = 1.0`):
        //      1.0 * 55.0 = 55.0° (Hits the absolute maximum peak angle).
        let initialRotation = rotationProgress * carouselConfig.cardPeakRotation
        
        // --- The Organic Fan (Exponential Rotation Decay) ---
        // Smoothly reduces the extreme, sharp angle of the active side cards down to a
        // gentle, resting angle deep in the background stack. This creates a highly
        // realistic, infinite "deck of cards" fanning effect that never mathematically breaks.
        //
        // 1. The Linear Trap:
        //    - If we simply subtracted a fixed number (e.g., `initialRotation - 9.0` per card),
        //      the math would eventually hit zero and go negative. If you had 20 cards,
        //      the cards deep in the back would start folding completely backwards!
        //
        // 2. The Asymptotic Math (`exp`):
        //    - `exp(-x)` calculates Euler's number (e) raised to a negative power.
        //    - In plain English, this creates an "asymptotic decay" curve. Instead of
        //      subtracting a hard number, it multiplies the angle by a fraction that gets
        //      smaller and smaller, but never actually hits 0.0.
        //    - The cards will get closer and closer together, mimicking how thick objects
        //      compress in real life, but they will never flatten out or flip backwards.
        //
        // 3. Numeric Example (Assuming initialRotation = 55.0, decayRate = 0.35):
        //    - First Side Card (`excessDepth = 0.0`):
        //      exp(-0.0) = 1.0. (55.0 * 1.0 = 55.0°). Holds the absolute peak rotation.
        //    - Card 2 in stack (`excessDepth = 1.0`):
        //      exp(-0.35) = ~0.70. (55.0 * 0.70 = 38.5°). Drops by 16.5 degrees.
        //    - Card 3 in stack (`excessDepth = 2.0`):
        //      exp(-0.70) = ~0.50. (55.0 * 0.50 = 27.5°). Drops by 11.0 degrees.
        //    - Card 4 in stack (`excessDepth = 3.0`):
        //      exp(-1.05) = ~0.35. (55.0 * 0.35 = 19.2°). Drops by 8.3 degrees.
        //
        // 4. The Visual Result:
        //    - Notice how the gap between the angles shrinks (16.5 -> 11.0 -> 8.3).
        //      This natural slowing down perfectly mimics a thumb fanning out a real
        //      deck of playing cards!
        let rotationMagnitude = initialRotation * exp(-excessDepth * DeafultCarouselConfig.Layout.fanningDecayRate)
        // --- The Symmetrical Twist (Directional Rotation Application) ---
        // Converts the raw, absolute magnitude of rotation into a direction-aware
        // 3D angle. This specific math is the secret to making the carousel fold
        // inward symmetrically like an open book, rather than all cards facing
        // the exact same way like a tilted deck of blinds.
        //
        // 1. The 3D Y-Axis Problem:
        //    - In SwiftUI's `rotation3DEffect`, rotating around the vertical Y-axis has
        //      a strict mathematical rule: a positive angle twists the right edge of a
        //      view away from the camera, and a negative angle twists the left edge away.
        //    - If we applied our pure `rotationMagnitude` to every card, the left side
        //      would fold beautifully towards the center, but the right side would fold
        //      outward towards the edge of the screen, breaking the 3D illusion!
        //
        // 2. The Inversion Trick (`-Double(...)`):
        //    - We need the right-side cards to behave inversely to the left-side cards.
        //    - We take our previously calculated `direction` (+1.0 for right, -1.0 for left),
        //      and we forcefully flip its mathematical sign using the leading `-`.
        //    - This simple flip guarantees that cards on the right get a negative rotation
        //      (folding inward to the left), and cards on the left receive a double-negative,
        //      resulting in a positive rotation (folding inward to the right).
        //
        // 3. Numeric Example (Assuming rotationMagnitude = 55.0°):
        //    - The Center Card (`direction = 1.0`, `magnitude = 0.0`):
        //      -(1.0) * 0.0 = 0.0° (Faces directly forward, no rotation).
        //    - A Right-Side Card (`direction = 1.0`, `magnitude = 55.0`):
        //      -(1.0) * 55.0 = -55.0° (The negative angle twists it left, facing the center).
        //    - A Left-Side Card (`direction = -1.0`, `magnitude = 55.0`):
        //      -(-1.0) * 55.0 = +55.0° (The positive angle twists it right, facing the center).
        let rotation = -Double(direction) * rotationMagnitude
        
        // --- The Shrinkable Margin (Scale Inversion) ---
        // Converts your final target size into a calculated "loss percentage."
        // This acts as the mathematical ceiling for how much smaller a card is
        // allowed to get as it fades into the background stack.
        //
        // 1. The Animation Problem:
        //    - If your config dictates that background cards should shrink to 85% size
        //      (`cardScale = 0.85`), we can't easily animate that directly using our
        //      depth percentage (0.0 to 1.0).
        //    - We need to know the *exact amount of size we are allowed to lose*.
        //
        // 2. The Inversion Math (`1.0 - x`):
        //    - By subtracting your target scale from 1.0 (which represents 100% full size),
        //      we flip the number. Instead of knowing "what size it should end up at,"
        //      we now know "exactly how much size it needs to lose to get there."
        //    - This sets up the perfect multiplier for the final scale calculation.
        //
        // 3. Numeric Example (Assuming cardScale = 0.85):
        //    - Calculation: 1.0 - 0.85 = 0.15.
        //    - This means our "animatable range" is exactly 15%.
        //    - Later, if a card is halfway through a swipe (50% depth), we simply multiply
        //      0.50 * 0.15, meaning the card must lose 7.5% of its total size.
        //    - If it's fully pushed back (100% depth), it loses the full 15%, landing
        //      perfectly and safely on your 0.85 target without ever shrinking infinitely!
        let scaleRange = 1.0 - DeafultCarouselConfig.Layout.cardScale
        // --- The "Pop" Effect (Ease-In Scale Interpolation) ---
        // Converts the linear distance of the swipe into a delayed, non-linear shrink.
        // This specific curve forces the active card to stay at nearly 100% size for
        // a fraction of a second longer as it begins to slide, creating a striking
        // visual "pop" that distinctly separates the hero card from the background stack.
        //
        // 1. The Power Curve Difference (Ease-In vs. Ease-Out):
        //    - Earlier, we used an "Ease-Out" curve for rotation (`1.0 - pow(1.0 - x, n)`)
        //      because we wanted the twist to happen instantly.
        //    - Here, we use a pure "Ease-In" curve (`pow(x, n)`). Because multiplying a
        //      fraction by itself makes it smaller (e.g., 0.5 * 0.5 = 0.25), the shrinking
        //      effect is heavily delayed. The card holds onto its size until the very
        //      end of the swipe, where it finally shrinks rapidly into its resting slot.
        //
        // 2. The Final Assembly:
        //    - We take our "delayed progress" (`pow(...)`) and multiply it by the `scaleRange`
        //      we calculated in the previous step (e.g., 15%). This tells us exactly
        //      how much physical size to subtract.
        //    - Finally, we subtract that number from `1.0` (100% full size) to get the
        //      final multiplier for the SwiftUI `.scaleEffect()`.
        //
        // 3. Numeric Example (Assuming scaleCurvePower = 2.0, scaleRange = 0.15):
        //    - The Center Card (`clampedDepth = 0.0`):
        //      1.0 - (0.0^2 * 0.15) = 1.0. (Card is exactly 100% size).
        //    - The Danger Zone (`clampedDepth = 0.50`):
        //      1.0 - (0.5^2 * 0.15) -> 1.0 - (0.25 * 0.15) = 0.9625.
        //      (Even though the card is halfway across the screen, it is still at 96.2%
        //      size! This ensures it completely dominates the screen during the layer swap.)
        //    - First Side Card (`clampedDepth = 1.0`):
        //      1.0 - (1.0^2 * 0.15) -> 1.0 - 0.15 = 0.85.
        //      (Safely hits the exact target size for the background stack).
        let scale = 1.0 - (pow(clampedDepth, DeafultCarouselConfig.Layout.scaleCurvePower) * scaleRange)
        return CardLayout(zIndex: zIndex, offset: finalOffset, rotation: rotation, scale: scale)
    }
    
    func dragOnChange(_ value: DragGesture.Value) {
        if !isDragging {
            isDragging = true
            scrollPositionAtDragStart = scrollPosition
            
            lastFrameTime = 0
            velocity = 0
            stopSwipeEngine()
        }
        
        let dragDelta = -(value.translation.width) / swipeDistance
        let rawTargetPosition = scrollPositionAtDragStart + dragDelta
        
        let minIndex: CGFloat = 0.0
        let maxIndex: CGFloat = CGFloat(totalItems - 1)
        
        // Controls how "tight" the progressive spring is.
        // A lower number means a stiffer rubber band.
        let rubberBandTension: CGFloat = 0.2
        
        if rawTargetPosition < minIndex {
            // 1. Get the pure, positive distance the user pulled
            let overscroll = abs(rawTargetPosition - minIndex)
            
            // 2. Apply progressive stiffness (Square Root)
            let progressiveDistance = sqrt(overscroll) * rubberBandTension
            
            // 3. Subtract it from the minimum limit
            scrollPosition = minIndex - progressiveDistance
            
        } else if rawTargetPosition > maxIndex {
            // 1. Get the pure, positive distance
            let overscroll = abs(rawTargetPosition - maxIndex)
            
            // 2. Apply progressive stiffness (Square Root)
            let progressiveDistance = sqrt(overscroll) * rubberBandTension
            
            // 3. Add it to the maximum limit
            scrollPosition = maxIndex + progressiveDistance
            
        } else {
            // Normal 1-to-1 scrolling inside the safe zone
            scrollPosition = rawTargetPosition
        }
    }
    
    func dragOnEnded(_ value: DragGesture.Value) {
        isDragging = false
        lastFrameTime = 0
        
        let releaseVelocity = -(value.velocity.width / swipeDistance)
        velocity = releaseVelocity
        
        let projectionLandingPosition = (scrollPosition + (releaseVelocity * DeafultCarouselConfig.Gesture.swipeProjectionMultiplier)).rounded()
        
        targetScrollPosition = max(0, min(projectionLandingPosition, CGFloat(totalItems - 1)))
        
        startSwipeEngine()
    }
}

struct ContentView<Content: View>: View{
    @State private var vm: CarouselViewModel
    
    private var content: (Int) -> Content
    private var reflection: Reflection
    private var carouselConfig: CarouselConfig
    init(
        totalItems: Int,
        startIndex: Int = 0,
        reflection: Reflection = .reflection(ReflectionConfig()),
        carouselConfig: CarouselConfig = CarouselConfig(),
        @ViewBuilder content: @escaping (Int) -> Content
    ) {
        self._vm = State(wrappedValue: CarouselViewModel(totalItems: totalItems, startIndex: startIndex))
        self.reflection = reflection
        self.carouselConfig = carouselConfig
        self.content = content
    }
    
    var body: some View {
        ZStack {
            ForEach(vm.visibleRange, id: \.self) { index in
                let layout = vm.layout(carouselConfig: carouselConfig, for: index)
                
                content(index)
                    .withReflection(reflection: reflection)
                    .scaleEffect(layout.scale)
                    .rotation3DEffect(
                        .degrees(layout.rotation),
                        axis: (x: 0, y: 1, z: 0),
                        perspective: 0.5
                    )
                    .offset(x: layout.offset, y: 0)
                    .zIndex(layout.zIndex)
                
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged(vm.dragOnChange)
                .onEnded(vm.dragOnEnded)
        )
    }
}

struct ReflectionModifier: ViewModifier {
    let reflection: Reflection
    
    @State private var height: CGFloat = 0
    
    func body(content: Content) -> some View {
        if case .reflection(let config) = reflection {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                .layerEffect(
                    ShaderLibrary.reflectionEffect(
                        .float(height),
                        .float(config.gap),
                        .float(config.fade),
                        .float(config.dim)
                    ),
                    maxSampleOffset: .init(width: 0, height: height + config.gap)
                )
        } else {
            content
        }
    }
}

extension View {
    func withReflection(reflection: Reflection) -> some View {
        modifier(ReflectionModifier(reflection: reflection))
    }
}

private enum ReflectionPreview {
    case gap
    case fade
    case dim
    
    var title: String {
        switch self {
        case .gap: return "Gap"
        case .fade: return "Fade"
        case .dim: return "Dim"
        }
    }
}

private enum CarouseConfigPreview {
    case tightSpacing
    case centerGap
    case peakRotation
    
    var title: String {
        switch self {
        case .tightSpacing: return "Tight Spacing"
        case .centerGap: return "Center Gap"
        case .peakRotation: return "Peak Rotation"
        }
    }
}

#Preview {
    @Previewable @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Previewable @State var carouselConfigActiveTab: CarouseConfigPreview = .tightSpacing
    @Previewable @State var tightSpacing: CGFloat = DeafultCarouselConfig.Layout.tightSpacing
    @Previewable @State var centerCap: CGFloat = DeafultCarouselConfig.Layout.centerGap
    @Previewable @State var peakRotation: CGFloat = DeafultCarouselConfig.Layout.cardPeakRotation
    
    @Previewable @State var reflectionActiveTab: ReflectionPreview = .gap
    @Previewable @State var gap: CGFloat = DeafultCarouselConfig.Layout.cardReflectionGap
    @Previewable @State var fade: CGFloat = DeafultCarouselConfig.Layout.cardReflectionFade
    @Previewable @State var dim: CGFloat = DeafultCarouselConfig.Layout.cardReflectionDim
    
    var selectedReflectionValueBinding: Binding<CGFloat> {
        Binding<CGFloat>(
            get: {
                switch reflectionActiveTab {
                case .gap: return gap
                case .fade: return fade
                case .dim: return dim
                }
            },
            set: { newValue in
                switch reflectionActiveTab {
                case .gap: gap = newValue
                case .fade: fade = newValue
                case .dim: dim = newValue
                }
            }
        )
    }
    
    var selectedCarouseConfigValueBinding: Binding<CGFloat> {
        Binding<CGFloat>(
            get: {
                switch carouselConfigActiveTab {
                case .tightSpacing: return tightSpacing
                case .centerGap: return centerCap
                case .peakRotation: return peakRotation
                }
            },
            set: { newValue in
                switch carouselConfigActiveTab {
                case .tightSpacing: tightSpacing = newValue
                case .centerGap: centerCap = newValue
                case .peakRotation: peakRotation = newValue
                }
            }
        )
    }
    
    VStack {
        VStack(alignment: .leading) {
            Picker("Carouse Config", selection: $carouselConfigActiveTab) {
                Text("Tight Spacing").tag(CarouseConfigPreview.tightSpacing)
                Text("Center Gap").tag(CarouseConfigPreview.centerGap)
                Text("Peak Rotation").tag(CarouseConfigPreview.peakRotation)
            }
            .pickerStyle(.segmented)
            
            Text("Carousel Config: \(carouselConfigActiveTab.title)")
            Slider(value: selectedCarouseConfigValueBinding, in: 0...500.0)
            
            Picker("Reflection", selection: $reflectionActiveTab) {
                Text("Gap").tag(ReflectionPreview.gap)
                Text("Fade").tag(ReflectionPreview.fade)
                Text("Dim").tag(ReflectionPreview.dim)
            }
            .pickerStyle(.segmented)
            
            Text("Reflection: \(reflectionActiveTab.title)")
            Slider(value: selectedReflectionValueBinding, in: 0...100.0)
        }
        .font(.title2)
        .padding(.bottom, 50)
        .padding(10)
        
        ContentView(
            totalItems: 1_000,
            startIndex: 0,
            reflection: .reflection(ReflectionConfig(
                gap: gap,
                fade: fade,
                dim: dim
            )),
            carouselConfig: CarouselConfig(
                tightSpacing: tightSpacing,
                centerGap: centerCap,
                cardPeakRotation: peakRotation
            )
        ) { index in
            Text("\(index)")
                .font(.system(size: 75,design: .rounded))
                .foregroundColor(.black)
                .frame(width: 200, height: 300)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(.white)
                        .stroke(Color.black, lineWidth: 1)
                )
        }
        if horizontalSizeClass == .compact {
            Spacer()
        }
    }
}

#Preview {
    ContentView(
        totalItems: 1_000,
        startIndex: 0
    ) { index in
        Text("\(index)")
            .font(.system(size: 75,design: .rounded))
            .foregroundColor(.black)
            .frame(width: 200, height: 300)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(.white)
                    .stroke(Color.black, lineWidth: 1)
            )
    }
}
