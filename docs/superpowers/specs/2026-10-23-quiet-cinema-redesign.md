# Nova Quiet Cinema Redesign

## Intent

Nova should feel like a focused personal media library on iPhone and iPad, and like a first-class ten-foot viewing experience on Apple TV. The redesign keeps the existing near-black cinematic identity while removing oversized, repetitive, and decorative interface treatments.

## Platform direction

- iPhone and iPad use “Quiet Cinema”: compact native spacing, restrained artwork, direct controls, and Library/Continue Watching as the primary product hierarchy.
- tvOS uses “Apple TV, properly”: cinematic artwork, remote-friendly focus, generous spacing, and a minimal set of high-confidence actions.
- Both platforms share typography, color, content, accessibility behavior, and navigation meaning; density and composition adapt by platform.

## Required changes

1. Reduce the Home hero height on iPhone and iPad. Keep tvOS cinematic rather than shrinking it to handheld proportions.
2. Present only Play/Resume and one More Info action in hero content. Remove duplicated detail actions and hero-level queue management.
3. Use one fixed Nova accent everywhere. Artwork may provide imagery, but never changes application chrome or controls.
4. Reduce component corner radii and remove decorative material/glass from the Home hero, Library header/actions, phone navigation, and related touched surfaces.
5. Make the iPhone composition more compact: smaller vertical gaps, a shorter Library header, and a native bottom navigation surface.
6. Place Continue Watching immediately after the Home hero and keep Library prominent in navigation and quick access.

## Visual constraints

- Near-black neutral canvas and white primary action.
- System typography and SF Symbols.
- Artwork is content, not a source of UI color.
- Gradients are allowed only as legibility scrims over artwork.
- No neon accents, floating glass cards, decorative blur panels, generated artwork, or new ornamental effects.
- One restrained radius scale; posters may retain their existing artwork-specific radius.

## Behavioral constraints

- Preserve playback, detail navigation, queue management outside the hero, deep links, tab state, Dynamic Type, VoiceOver labels, Reduce Motion, and tvOS default focus.
- Keep all current data and persistence contracts unchanged.
- No new package or runtime dependency.

## Validation

- Unit tests pin the platform hero metrics and primary navigation order.
- iOS and tvOS builds must compile.
- Source review confirms no artwork-accent derivation remains on redesigned presentation paths and no duplicate hero detail action remains.
