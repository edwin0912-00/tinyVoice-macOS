import AppKit

/// The app's single named vocabulary for colour, type, spacing and shape.
///
/// A design audit of `Sources/WhisperType` (see `loop/inputs/decisions.md`
/// entry 82 and the audit report this file implements) found no shared
/// style, theme, metrics or design-token type anywhere for window-level UI:
/// 10 hardcoded chromatic colour literals (three of them separately-tuned
/// "You" violets for the identical concept, declared independently in three
/// different files with nothing to reference), 5 corner radii, 10 type
/// sizes, 10 stack spacings and 3 table row heights, each surface choosing
/// its own subset on its own.
///
/// Every constant below is read from a value that already existed -
/// `NotchAssistantPanel.swift` (the one surface the owner approved, 3
/// September, "так, і все", `loop/inputs/decisions.md` entry 82) wherever it
/// already set one, and a value two or more files had already,
/// independently, converged on wherever the notch is silent (it is a
/// dark-only overlay by design and was never meant to answer what a plain
/// titled window's background looks like). Nothing here is a new number
/// invented for this pass - each token's own comment names the line it was
/// read from, so the citation can be checked rather than trusted.
///
/// `NotchAssistantPanel.swift` itself is not changed to consume these - it
/// is the approved reference these tokens were read out of, and the audit
/// that led here treats it as "do not change". `DesignTokensTests` pins the
/// two colours this file promotes to app-wide status
/// (`accentIdentity`/`accentGuest`) against that file's own
/// `youColour`/`guestColour`, so the approved panel and this vocabulary can
/// never quietly drift apart.
enum DesignTokens {

    // MARK: - Surface colours

    /// Flat backgrounds (and the one native material) a window's content
    /// sits on. See `Surface.Overlay`'s own doc comment for the one rule
    /// that keeps translucency from spreading past the notch.
    enum Surface {
        /// Every ordinary window's own background - already the default
        /// everywhere in this app except it was never spelled out as a
        /// token before now.
        static let window = NSColor.windowBackgroundColor

        /// An elevated content block inside a window - already
        /// `MemoryWindowController`'s own choice for its output scroll view
        /// and `MemoryTimelineView` (`MemoryWindowController.swift:139,153`,
        /// both `.textBackgroundColor` with `layer?.cornerRadius = 8`, i.e.
        /// this colour paired with `Radius.small`).
        static let card = NSColor.textBackgroundColor

        /// Library's source list - a native material that already adapts
        /// to light/dark for free; named here as the pattern to keep, not
        /// to replace.
        static let sidebarMaterial = NSVisualEffectView.Material.sidebar

        /// A translucent/glass material is used **only** for a surface
        /// that floats over arbitrary desktop content with no window
        /// chrome of its own (the notch panel and its callout, or a future
        /// in-call HUD of the identical class) - never inside a titled
        /// window, and never a custom flat-colour layer standing in for a
        /// system material either. Every ordinary titled window uses
        /// `Surface.window`/`Surface.card` and the semantic `Color` trio
        /// below.
        enum Overlay {
            /// `NSGlassEffectView.tintColor` on macOS 26+
            /// (`NotchAssistantPanel.swift:434`,
            /// `makeGlass(cornerRadius:)`) - the approved panel's own glass.
            static let glassTint = NSColor(calibratedRed: 0.05, green: 0.05, blue: 0.07, alpha: 0.16)
        }
    }

    // MARK: - Text colours

    enum Color {
        // Windowed surfaces: the semantic NSColors, named so every window
        // reaches for the same three names instead of reaching for
        // `.labelColor` et al. independently - the value never changes,
        // only the vocabulary does. `AssistantPanelView.swift` already used
        // exactly these three colours correctly everywhere before this
        // pass; per the audit it is "the model other windows should copy,
        // not a surface that needs its colours fixed".
        static let textPrimary = NSColor.labelColor
        static let textSecondary = NSColor.secondaryLabelColor
        static let textTertiary = NSColor.tertiaryLabelColor

        /// The one "this is you" identity colour, for windowed and overlay
        /// surfaces alike - `NotchAssistantPanelController.youColour`
        /// (`NotchAssistantPanel.swift:148`), the approved panel's own
        /// value, promoted to the app's single identity token. Replaces
        /// three independently-tuned violets for the identical concept:
        /// `SpeakerColorAssigner.you` (`MeetingWindowController.swift:18`),
        /// `AppDelegate.meetingRecordTint` (`AppDelegate.swift:780`, a
        /// second, separate redeclaration of that same literal) and
        /// `AppDelegate.meetingSummaryTint` (`AppDelegate.swift:783`).
        /// `DesignTokensTests.testAccentIdentityIsTheApprovedPanelsOwnValue`
        /// pins this against `NotchAssistantPanelController.youColour`
        /// directly, so the two can never drift.
        static let accentIdentity = NSColor(calibratedRed: 0.72, green: 0.64, blue: 1.00, alpha: 1)

        /// The ONLY sanctioned exception to one identity colour:
        /// `accentIdentity`'s paler violet loses contrast at very small
        /// sizes, so the status-bar glyph and any identity dot under
        /// roughly 8pt keep this deeper value instead - the exact literal
        /// `SpeakerColorAssigner.you` / `AppDelegate.meetingRecordTint`
        /// already used (`MeetingWindowController.swift:18`,
        /// `AppDelegate.swift:780`). Named here so it reads as one
        /// deliberate, documented exception, not a fourth undocumented
        /// violet sitting beside the other three.
        static let accentIdentityGlyph = NSColor(calibratedRed: 0.62, green: 0.42, blue: 0.96, alpha: 1)

        /// The second-speaker identity colour, everywhere -
        /// `NotchAssistantPanelController.guestColour`
        /// (`NotchAssistantPanel.swift:149`), the approved panel's own
        /// value.
        static let accentGuest = NSColor(calibratedRed: 1.00, green: 0.80, blue: 0.50, alpha: 1)

        /// The teaching colour - the honey gold the notch already wears for
        /// the whole of a glossary pass, at that pass's full energy
        /// (`overlay-core.js`, `amberFor()`'s upper stop, rgb 255/208/116).
        /// Written as the overlay's own three bytes rather than as rounded
        /// decimals so the two can be compared by eye in a diff.
        ///
        /// It sits close to `accentGuest`, and that is deliberate rather
        /// than an oversight: the two never share a surface - guest is a
        /// speaker's colour inside a transcript, teaching is a state of the
        /// app shown on the notch and in the menu - and the canon's four
        /// state colours (crimson dictates, white refines, violet meets,
        /// gold teaches) require a gold that can be tuned against the other
        /// three without dragging a speaker's colour along with it.
        static let accentTeaching = NSColor(
            calibratedRed: 255.0 / 255.0,
            green: 208.0 / 255.0,
            blue: 116.0 / 255.0,
            alpha: 1
        )

        /// The overlay's own white-at-N%-alpha vocabulary, named here as
        /// the approved panel's complete internal vocabulary rather than
        /// left as the ad hoc literals its own doc comment already flags
        /// as unguarded ("nothing stops a twelfth ad hoc alpha being added
        /// next to them"). `NotchAssistantPanel.swift` itself is not
        /// changed to read these - see this file's own top doc comment for
        /// why - so this is documentation-and-a-name for a future
        /// overlay-class surface, not a live dependency today.
        enum Overlay {
            /// Row text and the callout body -
            /// `NotchAssistantPanel.swift:291,796`.
            static let textPrimaryAlpha: CGFloat = 0.94
            /// The callout's source line -
            /// `NotchAssistantPanel.swift:295`.
            static let textSecondaryAlpha: CGFloat = 0.42
            /// The small-caps tag ("ANSWERS") -
            /// `NotchAssistantPanel.swift:401`.
            static let textTertiaryAlpha: CGFloat = 0.34
            /// A changed row's old text as it blurs out beneath the new
            /// one - `NotchAssistantPanel.swift:763`, `leave(previousText:)`.
            static let ghostAlpha: CGFloat = 0.88
            /// The rim stroke's middle and inner gradient stops -
            /// `NotchAssistantPanel.swift:387-388`.
            static let rimOuterAlpha: CGFloat = 0.16
            static let rimInnerAlpha: CGFloat = 0.06
            /// The notch's own black "pour" gradient, top to bottom -
            /// `NotchAssistantPanel.swift:347-349`. The bottom stop is
            /// white 0.02, not 0.0 - `pourBottomWhite` below.
            static let pourTopAlpha: CGFloat = 0.40
            static let pourMidAlpha: CGFloat = 0.10
            static let pourBottomAlpha: CGFloat = 0.04
            static let pourBottomWhite: CGFloat = 0.02
        }
    }

    // MARK: - Type scale

    /// Four named fonts plus the overlay's own row size - collapses the
    /// audit's observed 9.5/10/10.5/11/12/12.5/13/15/18/20pt (10 sizes,
    /// every surface picking its own 3-6-size subset independently) down
    /// to this one scale. Exposing the raw `*Size` alongside each composed
    /// `NSFont` lets a call site that structurally needs a different trait
    /// on the identical size - `.monospacedDigitSystemFont` for a ticking
    /// clock, an italic conversion for provisional text - build one without
    /// reintroducing a bare numeric literal.
    enum Font {
        static let titleSize: CGFloat = 18
        static let headingSize: CGFloat = 13
        static let bodySize: CGFloat = 13
        static let captionSize: CGFloat = 11
        /// Overlay-class only.
        static let overlayRowSize: CGFloat = 15

        /// `LiveMeetingWindowController.swift:405`'s own clock - the one
        /// thing in that window meant to read first, kept as this scale's
        /// top step.
        static let title = NSFont.systemFont(ofSize: titleSize, weight: .semibold)
        /// Section headers, sidebar row titles, table headers, and a
        /// panel's own name label - `AssistantPanelView.swift:549`'s
        /// "Assistant" heading is exactly this case.
        static let heading = NSFont.systemFont(ofSize: headingSize, weight: .semibold)
        /// Transcript lines, output text, ordinary row text.
        static let body = NSFont.systemFont(ofSize: bodySize, weight: .regular)
        /// Metadata, hints, timestamps, subtitles, footer lines.
        static let caption = NSFont.systemFont(ofSize: captionSize, weight: .regular)
        /// The notch's own transcript-row text
        /// (`NotchAssistantPanel.swift:795`, `makeRow`, 15pt medium, white
        /// at 94% alpha). Kept distinct because it sits on glass, not a
        /// window background.
        static let overlayRow = NSFont.systemFont(ofSize: overlayRowSize, weight: .medium)
    }

    // MARK: - Spacing scale

    /// Collapses the audit's observed 1/2/3/4/5/6/8/9/10/22pt (10 values)
    /// down to 4 steps.
    enum Spacing {
        /// `LiveMeetingWindowController.swift:419` (the header stack) and
        /// `AssistantPanelView.swift:592,763` (the panel's own top-level
        /// spacing and its "Draft" heading stack) already independently
        /// agreed on this value.
        static let xs: CGFloat = 4
        /// The approved panel's own `calloutGap`
        /// (`NotchAssistantPanel.swift:181`); also
        /// `LiveMeetingWindowController.swift:409` and
        /// `AssistantPanelView.swift:600`.
        /// `DesignTokensTests.testSpacingSMatchesTheApprovedPanelsCalloutGap`
        /// pins this against `NotchAssistantPanelController.calloutGap`
        /// directly.
        static let s: CGFloat = 8
        /// `KnowledgeWindowController.swift:459` and the three
        /// `setCustomSpacing(12, after:)` calls already in
        /// `LiveMeetingWindowController.swift:504-506`.
        static let m: CGFloat = 12
        /// Window content insets' leading/trailing value - already the
        /// number five files independently chose for the identical
        /// purpose: `KnowledgeWindowController`,
        /// `LiveMeetingWindowController`, `MeetingWindowController`,
        /// `MemoryWindowController` and `SpeakerNamingWindowController`
        /// each root-stack `constant: 20` / `constant: -20`. Root
        /// top/bottom insets in that same shared pattern are `Spacing.m`
        /// plus a fixed 6pt (i.e. 18pt) - see
        /// `LiveMeetingWindowController.buildPanel()`'s own comment at the
        /// call site for why 18 is kept as that sum rather than promoted
        /// to a fifth spacing step.
        static let l: CGFloat = 20
    }

    // MARK: - Corner radii

    enum Radius {
        /// Any small identity/status dot. `LiveMeetingWindowController`'s
        /// own dot now builds straight from this constant, with no second
        /// copy of the number left in that file to drift from it. Retires
        /// the stray 3pt copy at `MeetingWindowController.swift:861` only
        /// in name, not in code - that file is out of scope for this pass
        /// (not one of the two this pass edits), flagged here rather than
        /// silently left mismatched.
        static let dot: CGFloat = 4
        /// Cards, tables-as-cards - `MemoryWindowController.swift:139,153`,
        /// already used twice for `scroll`/`timelineView`.
        static let small: CGFloat = 8
        /// Callouts, popovers - the notch callout's own value
        /// (`NotchAssistantPanel.swift:183`, `calloutRadius`; that
        /// constant is `private` to `NotchAssistantPanelController`, so
        /// this is a documented copy of its value, not a live reference).
        static let medium: CGFloat = 16
        /// The notch panel itself, only -
        /// `NotchAssistantPanel.swift:157`, `bottomRadius`. Not expected to
        /// appear in any windowed surface.
        /// `DesignTokensTests.testRadiusLargeMatchesTheApprovedPanelsBottomRadius`
        /// pins this against `NotchAssistantPanelController.bottomRadius`
        /// directly.
        static let large: CGFloat = 34
    }

    // MARK: - Row height

    /// One shared row height for "one row = one speaker/meeting" tables -
    /// already `MeetingWindowController.swift:251,335` (`meetingsTable`,
    /// `transcriptTable`) and `KnowledgeWindowController.swift:522`
    /// (`peopleTable`), the value two files had already, independently,
    /// converged on. `SpeakerNamingWindowController`'s own 26pt/30pt tables
    /// are the ones the audit names as needing to move onto this constant
    /// - out of scope for this pass, since that file is not one of the two
    /// this pass edits.
    enum RowHeight {
        static let standard: CGFloat = 44
    }
}
