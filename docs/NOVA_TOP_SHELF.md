# Nova on the Apple TV Home Screen

Nova's static Top Shelf artwork remains the default. On tvOS, open Settings → Experience → Home & Profiles → Apple TV Home Screen and enable **Show Library Titles in Top Shelf**. Put Nova in the Apple TV's top app row to see it. Choosing a card opens its title details in Nova; it does not automatically start playback.

The switch is local to this Apple TV and is not shared through iCloud or exported. Guest Mode, multiple Nova profiles, or a kids profile turn it off and clear the dedicated Top Shelf snapshot. After returning to a single adult profile, Nova does not automatically resume publication. This is the shared Nova library, not a private or separately partitioned profile history. The extension uses only public IMDb/TMDB title identifiers and approved artwork URLs; private source URLs, provider IDs, credentials, episode details, and watch percentages are not published. If no titles qualify, tvOS displays the existing static image.

## Release smoke test

- The tvOS app embeds `NovaTopShelf.appex` with child ID `com.nova.app.tvos.topshelf`. A signed release needs this extension ID in the same team and the existing `group.nova.ios` App Group enabled for both app and extension. No legacy application ID or URL scheme changes.
- On an Apple TV with the signed build, move Nova to the top app row. Verify static art before opt-in; then check both rows with eligible library items, tap a title to verify routing, and turn the switch off to verify static art again.
- Repeat opt-in, then exercise Guest Mode and adding/editing a kids profile. Verify cards clear, and that disabling Guest Mode or removing the extra profile does not silently opt the TV back in.
- Run the policy checks locally:
  `xcrun swiftc -module-cache-path /tmp/nova-top-shelf-module-cache Nova/App/WidgetShared.swift NovaTopShelf/TopShelfPolicy.swift scripts/TopShelfPrivacyChecks.swift -o /tmp/nova-top-shelf-checks && /tmp/nova-top-shelf-checks`
