# Feature backlog and acceptance goals

This document records requested behavior, including historical goals. It is a backlog, not a claim that any item is implemented or verified. Current requests take precedence over older design details when they conflict. Keep private configuration contents, subscription URLs, credentials, and machine-local paths out of this file, logs, and reports.

## Current requests

- When Start has no config, offer the available managed subscriptions preselected. Continue imports checked sources and starts Auto. Cancel leaves the app disconnected.

- In the private diagnostics draft, count completed manual and Auto starts, classify failures and measure ping and switch outcomes. Reuse the daily upload and show deduplicated rates and sample sizes by platform and version in Telegram for yesterday or seven complete Tehran days.

- Keep Auto stable during recognized sign-in, payment and AI sessions. Defer latency-only switches for 90 seconds after activity while preserving manual switches and verified outage recovery. Detect explicit region denials in service probes without inspecting user traffic.
- In the generated rules profile, send Iranian domains and resolved Iranian IP ranges directly, including the internationalized Iranian suffix. Keep the cached providers up to date across startup.

- When switching from Auto to Manual, keep the current server, including subscription routes. Long-press Manual to choose from the eight best measured routes. Handle Android notification switches in the background without opening an activity.
- Confirm improvements with a fresh comparison of both routes and keep inconclusive network failures out of active server scoring.
- In the private diagnostics build, include Android manufacturer, model, OS release and API level with enabled statistics. Show them in the admin installation list. Exclude personal device names, hardware identifiers and serials.

- In the requested private diagnostics build, summarize route health and switch decisions per half hour. Upload completed Tehran days with consent, cap daily diagnostic traffic below 2 MB, and expire reports after seven days. Exclude destinations, IPs, credentials and configuration contents.

- Restore dashboard customization from a top-level settings control: users can add, remove, and arrange available cards. Preserve the desktop layout and menus users liked, and balance automatic behavior with meaningful customization.
- Make labels visible and responsive to language changes throughout the app, including the dashboard, configuration names, import popup, and settings. Verify contrast, Persian text, and RTL layout on device.
- Diagnose and repair connection and ping failures with real configurations and device debugging. Distinguish timeout from other failures and show useful results. Reuse cached dependencies where possible and use the Android Myket workflow for Android setup.
- Open the default configuration list by default. Import subscription links as profiles and individual configurations into the default list. Keep the list current and compact; select an individual entry to activate it and select Default to return to Auto.
- Animate progress in place in the refresh header control. Show separate counters for default entries and subscriptions when each has work, then show a completion check. Use dialogs for cancellation confirmation and review. Let users choose the disposition of entries before applying the changes.
- Provide delete, share, and form-based edit actions for configurations. Show type, name, IP, and country flag without crowding the list. Support swipe actions for delete and ping, with motion consistent with the existing Liquid Glass interface. Default-list expansion and popups should animate coherently.
- Put Manual and Allow LAN on one mobile dashboard row. Show the current IP and port with a copy action every time Allow LAN is enabled. Rename Access Control to App list and repair its settings menu. Explain WebDAV in settings while retaining the capability.
- Hide empty sections, unavailable source selectors, and zero progress counts. Cache contributor availability and use known country colors and ping state in configuration rows.
- Make Cloudflare-managed subscriptions and ad enablement operable; diagnose Telegram user-list, logging, and ad activation failures end to end on the user's device. Paginate bot lists and respect callback and inline current-chat constraints as data grows.
- Debug promptly, request a build or release when authorized, and report actual results. Prefer preserving features and avoid unnecessary heavy changes. The user requested efficient delegation and direct ownership of sensitive services.
- Make dashboard cards interactive. Show per-outbound download and upload in a mobile sheet or desktop popup, with resettable daily, weekly, and lifetime reports. Put session totals and switches in the persistent Android notification, with the verified exit country in its expanded view.
- Keep ping progress in the config header and on a row during swipe testing. Use distinct visual states for the active route and batch selection, animate the batch toolbar above navigation, and support QR sharing, copying, deleting, and activating one selected node.
- Distinguish subscriptions by name, URL file basename, and last update. Provide nested profile sections for servers, groups, rules, and providers, with validated editing. Preserve unedited protocol settings when presenting TLS, transport, and outbound controls.
- Show a prominent cancellable connection preloader, keep the last verified network details for the same route when a lookup fails, and resolve row countries from tested endpoint addresses and verified exits.
- Use the same session count for automatic configuration changes in the dashboard and Android notification. Keep traffic details in an anchored popup on desktop even when the window uses the narrow dashboard layout.
- Keep verified network details and pending lookups through tab changes. Make active configuration selection visible, use country colors, space subscription sheets, and present refresh counters in a connected two-lobe control with a cancellation preloader.
- On desktop, enable TUN for fresh settings and authorize the Ubuntu AppImage through its system helper. Keep desktop system proxy enabled by default.
- Show available managed subscriptions in desktop Configs with an Add button. List installed automatic subscriptions there too, and offer removed subscriptions again without silently reinstalling them.
- Order the desktop sidebar Dashboard, Configs, Servers, and Settings. Open connection details from Settings and offer Persian in a first-launch dialog when the desktop timezone suggests it.
- Stop foreground ping progress after the configurable number of successful tests, defaulting to eight, and open the review. Cache background subscription tests, suppress repeated failures temporarily, and keep healthy subscription candidates available for Auto without adding them to Default before confirmation.
- Remove the aggregate failure row under Default while keeping each configuration's result available.
- Keep imported configurations visible immediately, allow the Default configuration list to be resized by dragging its bottom handle, and show managed subscription offers below Default with explicit confirmation.
- Show refresh additions and removals side by side and omit unchanged configurations.
- Keep Telegram administration in one updated panel. Collect announcement drafts through temporary replies, support popup, phone notification, or both, and report unique views. Provide a visual chart of installation growth.
- Limit banners to the dashboard, give users a separate close action, and retire each banner after 30 seconds of foreground visibility without repetitive reloads. Honor per-placement cooldown and daily limits. Wait for Android interstitial readiness and distinguish provider availability from verified advertising revenue.
- Synchronize advertising provider readiness with deployed configuration, expose real platform coverage and placement failures in Telegram, and show installation growth, daily VPN-active installations, sessions, and traffic by period, with paginated version statistics.
- Offer an animated switch-server action beside Start and in the connected Android notification for Auto mode. Reuse verified alternative selection and keep automatic mode active; retract the action if no healthy alternative is available.
- Rank automatic candidates by measured latency, variation, success history, and freshness. Adapt probe concurrency and timeouts, use a network-scoped cache and progressive retry delays, and prefer a verified live backup before rebuilding the pool. Revalidate on network handover, preserve healthy routes through ordinary latency variations, and adjust health-check cadence to actual activity and degradation.
- Protect responsive game sessions from opportunistic route changes. Use passive transfer rates, fresh latency, stability, and recent user skips to assess alternatives. Confirm improvements and respect switch cooldowns. Show current route delay separately from IP reputation and check Internet reachability before blaming the configuration.
- In Rules mode, route Iranian domains and address ranges directly with separately cached and periodically updated external rule providers. Keep the last validated rules through download failures, preserve explicit process choices for tunneled destinations, and leave Global and Direct modes independent of this split routing.

## Historical product goals

### Configurations and connectivity

- Use a configuration-centered interface: a collapsible default list for individual NPVT, NPVS, and supported share links, with full profiles and personal subscriptions below it. Show the best tested entries in the compact view and offer all, including untested or failed entries. Provide individual and batch ping tests and a confirmed delete-all action.
- Validate imports independently so one invalid node does not prevent others from loading. Test a real HTTPS request through a candidate and verify traffic through the selected active route before reporting connection success. Surface failure without silently falling back to direct traffic. Preserve full profile DNS and routing rules.
- Offer simple Auto and Manual global selection. Persist per-app Auto or fixed-node choices independently of the global mode; report unavailable fixed nodes. Test alternatives before automatic switching, apply changes to new connections, and preserve established sessions. Limit per-app overrides to three and enable platform-specific identification only where verified.
- Form editing covers common and protocol-specific fields while preserving fields it does not expose; reject invalid changes without replacing the last good configuration. Retain a separate advanced code view.
- Show a profile's configurations and upstream information, with a header action to choose which sources join the default pool. Authorized shared subscriptions can feed that pool without exposing private data.

### Interface and desktop

- Keep the interface approachable and uncluttered. The mobile dashboard centers on connection status, network speed, and a concise connection summary with per-app traffic and available country/IP details. A connection row opens route selection; unknown locations remain explicitly unknown.
- Use Settings as the accessible home for common controls; make Requests reachable from connection details and place Resources and code editing under advanced features. Link contributors to the project rather than maintaining an inaccurate static list.
- Support Ubuntu x86_64 and Windows x86_64 with a responsive resizable window and system tray. Closing the window keeps the application available in the tray, with open, disconnect, and quit actions. Connection state, ping, transfer speed, and logs remain accessible.
- Historical desktop compatibility goals include importing authorized real samples, selecting profiles, producing valid Xray configuration where applicable, validating with Xray, and demonstrating traffic through each runnable profile. Report per-sample outcomes without recording secrets. Treat compatibility and connection as separate acceptance checks.

### Control plane, privacy, and delivery

- Control-plane synchronization should make the path from an authorized operator change through revision, client validation, and application observable. Provide sync-now and last-sync status, distinguish stale or removed sources from transport and advertisement-placement errors, and verify subscription and ad changes independently of actual ad-network delivery.
- Register each installation after it accepts the app policy, using its persistent random identifier and platform. Refresh its last visit at most once every three days. Keep aggregate session statistics and managed subscriptions separately configurable and enabled by default for new settings. Deliver public announcements regardless of either toggle, and repeat unfinished timed popups after an app restart.
- Reduce Android download size while retaining ARM64, ARMv7, and universal packages; measure actual build artifacts and report their sizes. Preserve existing platforms and diagnose release failures at their cause.
- Use semantic versioning: MAJOR for incompatible scope, MINOR for backward-compatible features, PATCH for fixes. Build codes increase monotonically; retrying a release or producing a snapshot is independent of the semantic version decision.
