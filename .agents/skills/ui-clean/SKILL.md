---
name: ui-clean
description: Review and fix AI-generated UI in the SuperApp Flutter codebase. Use for any new page, settings section, dialog, sheet, card or widget, and for any UI review. Removes noise from copy, borders, badges, color, icons, layout and behavior. Maps each rule to the SuperApp component library in AGENTS.md, lib/shared/widgets/, lib/shared/dialogs/ and lib/theme/.
---

# UI clean

This skill turns the "@gwevans6 UI corrections" list into SuperApp rules. Source: grant (@gwevans6), 2026-12-22. He reviewed 4,000+ coding sessions and listed the AI UI mistakes he corrects most. Apply these rules before you show a screen to Minh.

## Component library (use these, not raw Material)

AGENTS.md names these widgets. Use them wherever an equivalent exists:

- `SectionCard` (lib/shared/widgets/section_card.dart) — group a block of settings or content.
- `CustomBottomSheet` (lib/shared/widgets/custom_bottom_sheet.dart) — mobile sheets only. Never use a bottom sheet on desktop. Use a dialog or another pattern.
- `IosFormTextField` (lib/shared/widgets/ios_form_text_field.dart) and `IosCheckbox` (lib/shared/widgets/ios_checkbox.dart).
- `InteractiveDrawer` (lib/shared/widgets/interactive_drawer.dart).
- `IosNavRow`, `IosSwitchRow`, `IosRowDivider`, `IosSectionHeader`, `IosSectionFooter` (lib/shared/widgets/ios_settings_rows.dart).
- `IosTileButton` (lib/shared/widgets/ios_tile_button.dart), `IosTextButton`, `IosSwitch`, `IosDatePicker`, `IosTimePicker`, `action_sheet.dart`, `option_sheet.dart`, `form_sheet.dart`.
- `segmented_tabs.dart` and `sliding_segmented_tabs.dart` for tabs.
- `adaptive_spacing.dart`, `adaptive_layout.dart`, `adaptive_grid.dart`, `breakpoints.dart` and `ResponsiveHelper` (lib/shared/responsive/) for layout.
- `lib/theme/design_tokens.dart`: `AppSpacing` (xxs 4, xs 8, sm 12, md 16, lg 20), `AppRadii.capsule` (28), `AppShadows.soft`, `AppOverlayColors`.
- `lib/theme/app_semantic_colors.dart`, `surface_ladder.dart` and `custom_theme.dart` for color.
- `snackbar.dart` for feedback. `app_overlays.dart` for overlays. `collapsible_group_header.dart` for groups. `segmented_tabs.dart` for filters.
- Icons: `lucide_icons_flutter`. Never `Icons.*`. Never `IconSparkles` (see below).
- Motion: `flutter_animate` or `animations`.
- Separate desktop and mobile layouts for any page that is not trivial. Wire them through `ResponsiveHelper`.

Do not create a one-off button, card or field if the list above has one. Apply each change to all sibling pages that use the same component.

## Text

- Delete all text the user can act without. Do not over-explain, especially with sublabels.
- Use words customers understand. Use one term per concept on every surface. Do not leak codebase details or jargon into the UI.
- Put secondary explanations in tooltips, not in sublabels or walls of text. SuperApp has no tooltip wrapper in the shared list: use `tip_icon.dart` (`TipIcon`) or a short help affordance.
- Show each fact once per page.
- An HTML-style input (here: `IosFormTextField`) needs one label only. Add a sublabel only to show an error code.
- Write plain, literal copy. No slogans, cute headings, or "X, not Y" phrasing.
- Name the exact action on each button ("Create X", not "Submit"). Use `IosTextButton` or `IosTileButton`.
- No eyebrow labels, zero-padded numbering ("01"), or all caps.
- Never join words with separators (`word · word`, `a | b`). Use a layout that fits the content.
- All copy goes through the ARB files (`lib/l10n/app_en.arb`, `app_zh.arb`) and the product name uses `{appName}`, never a literal. See AGENTS.md > Localization and Code style.

## Less UI

- Be as minimal as reasonably possible. A page must not feel busy or overwhelm the user.
- Delete low-value data: counts, timestamps, KPI tiles and share bars, unless the user can act on them.
- Use the fewest borders possible, and never nest them.
- Never use a colored left border as an accent.
- Use a badge only for an exception the user must notice. Do not badge the default case or plain metadata.
- Use color for meaning only (`AppSemanticColors`).
- No glows, gradients, pulsing dots or decorative icons.
- Never use `IconSparkles`. Pick a lucide icon that matches the meaning.
- Hide a section that does not apply. Show an empty state with a CTA only when the user can add the missing data.

## Layout

- Use the proximity principle for every layout: related items sit close together, and larger gaps between groups give visual breaks.
- Put each control next to the thing it changes.
- Keep the main content above the fold on a 14-inch laptop, and check narrow widths. SuperApp is also used on a phone: verify the mobile layout through `ResponsiveHelper` breakpoints.
- Give each view one dominant element.
- Use the shared page container. Inside it, use the available width before wrapping or truncating. Do not add extra max widths to text.
- Align items exactly, and give sibling controls the same size.
- No layout shift: reserve space for loading, hover and selected states. Never change font weight on selection. Use the shared text input widgets for focus and selection behavior.

## Behavior

- Make the full row clickable, with a cue visible before hover (`IosNavRow`, `IosTileButton`).
- Show a summary first, and cap long lists with "Show more".
- Use one skeleton that matches the final layout. Never chain skeletons. Never flash an empty state while loading.
- Use one filled primary button per view.
- Never nest modals. Find or propose a different mechanism.
- On mobile, bottom sheets are allowed (`CustomBottomSheet`). On desktop, never use a bottom sheet; use a dialog.
- Keep tabs and filters in the URL when the surface has URLs, so views are shareable and survive a refresh.

## Consistency

- Reuse the existing component, and apply each change to all sibling pages.
- Keep pages simple but not bland, with one strong visual anchor.
- Show logos instead of words whenever possible for brands, dependencies and integrations.
- Use monospace only for literal machine text (code, commands, IDs) and the existing button and badge themes. Dropdown and menu options use the body font.
- Draw charts with straight lines and square marks. Always show isolated points.

## Design and process

- For a large redesign, draw about 3 structurally different options first, then wait for Minh's choice before coding.
- Study Mobbin or an alternative for inspiration and best practices.
- Critique your own screen, then delete more, before you show it.
- When you remove UI, clean up obsolete plumbing and zombie code in the same change. AGENTS.md > Code style forbids compatibility layers.

## Review checklist (copy this into the PR or reply)

1. Text: any sentence the user can act without? Remove it.
2. Text: any code term, slogan, "X, not Y", all caps, eyebrow or "01" number? Rewrite.
3. Less UI: any nested border, left accent border, decorative gradient, glow or `IconSparkles`? Remove.
4. Less UI: any badge on a default case or plain metadata? Remove.
5. Layout: control next to the thing it changes? Related items closer than groups?
6. Behavior: one primary button per view? Any nested modal?
7. Consistency: reuses the shared widget list, applied to all sibling pages?
8. Desktop: any bottom sheet left? Replace it with a dialog.
9. Copy: ARB keys and `{appName}` only? Run `python3 tool/l10n/translate.py check`.

## Out of scope

- CI: PR Checks runs analyze and tests on AWS (see AGENTS.md > Pre-commit checklist). Do not run the full test matrix locally before pushing.
