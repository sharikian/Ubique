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
