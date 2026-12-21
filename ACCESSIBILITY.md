# Accessibility

Fluxora is a native macOS app built with SwiftUI, and we want it to be usable by as many people as possible.

## Our Commitment

- Use native SwiftUI/AppKit controls so macOS accessibility features (VoiceOver, Full Keyboard Access, Dynamic Type where applicable, Reduce Motion, and Increase Contrast) work as expected.
- Provide meaningful labels for interactive elements, progress indicators, and download status.
- Do not rely on color alone to convey download state; pair color with text or icons.
- Support keyboard navigation for core flows such as adding, pausing, resuming, and cancelling downloads.
- Respect system appearance and text-size settings.

## Reporting Accessibility Issues

If you encounter an accessibility barrier in Fluxora, please open an issue using the Bug Report template and include:

- The macOS and Fluxora versions
- The assistive technology you use (for example VoiceOver or Full Keyboard Access)
- Steps to reproduce and what you expected to happen

Accessibility bug reports are treated as bugs, not feature requests.

## Contributing

When contributing UI changes, please check them with VoiceOver and keyboard-only navigation, and note accessibility testing in your pull request.
