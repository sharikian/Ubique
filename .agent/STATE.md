# Current Goal
Export and copy a selected NPVT profile as validated Xray JSON.

# Approved Design
Add CLI export to stdout or a new file, and copy to the system clipboard. Keep profile values out of logs and Git.

# Success Criteria
Real closed samples validate through Xray, export and copy produce the selected configuration, and existing tests pass.

# Current Slice
Completed export and clipboard integration in Linux and Windows CLI builds.

# Remaining Slices
None for this feature. Native Windows and real Wayland sessions were not available for verification.

# Verification
Nine existing unit tests passed. All four sample exports passed Xray validation; Linux X11 and Windows under Wine clipboard contents matched exports. Private file mode and overwrite refusal passed on Linux.

# Active Decisions
Exports are explicit; files do not overwrite existing paths. Clipboard backend availability is reported safely.

# Durable Lessons
The plaintext output contains credentials and must be treated as confidential.


Ubique integration: the root contains the Flutter app and NPVT importer.
Flutter dependencies were resolved through Myket with the original lockfile
restored unchanged. The pinned Go dependency was downloaded through Liara.
The patched exact-version native Linux core validated four NPVT profiles and
all four sent HTTPS requests through their own tunnels. Local self-signed TLS
tests confirmed that only an explicit insecure flag disables verification.
Flutter analysis passed; 18 import tests and 38 build-script tests passed (one
skipped). A Linux bundle was built using system SQLite and opened a window in
an isolated Xvfb check. The packaged GUI import and tray behavior still need
full interactive verification. A final Windows GUI build remains outstanding.
Samples and credentials remain outside Git.
