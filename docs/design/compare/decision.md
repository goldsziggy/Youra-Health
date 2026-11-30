# Compare: goals, together

The friendly league direction (mock 01) wins: rings make personal progress immediately legible, while substantial charts and day selection keep measurements close. The shared trail (02) gives too much space to narrative; the analytics studio (03) is useful but less welcoming. Mock 04 refines the chosen direction into light and dark appearances with more than sleep.

All images use synthetic sample data and were generated with the built-in imagegen tool. Exact prompts are in `prompts.md`. Generated chart labels are illustrative; the app uses native SwiftUI and Swift Charts bound to actual summaries.

## Implemented behavior

- Three concentric rings show average capped progress toward recorded sleep, steps, and active-energy goals. The central Goal score averages available goal observations (track/date pairs), 0–100.
- One star per goal met; no extra reward for exceeding a goal. Milestones at 1, 3, 5, and 7 goals and best recorded runs belong to the selected period. Missing days break a run but are never counted as zero measurements.
- Shared wins count dates when everyone selected met their own goal. Each track's standings use only dates with measurements and valid goals for every selected user; at least two users and three matching dates are needed. Ties share rank.
- Sleep, activity, recovery, and Goal score trends have day selection. Sleep-duration bars show actual per-night targets. Metric drilldowns include previous-period change, coverage, source details, and selected-day measurements. Steps, energy, efficiency, resting heart rate, and HRV are also accessible.
- Recovery and physiological values earn no stars. HRV comparisons require a single known matching method. Personal names and IDs are distinct; selection uses stable IDs.
- Adaptive light/dark colors, chart line patterns and point shapes, accessibility labels, and scrollable goal maps complement color coding.
- 7/14/30-day windows fetch the current and preceding periods. Missing historic movement goals remain unknown. Same-range refresh errors retain an explicitly labeled stale snapshot.

## Release dependency

Publish and update the self-hosted server before installing this app build: the new `/v1/comparison/history` endpoint and optional `steps_goal` / `active_energy_goal` upload fields require the matching image. Existing SQLite data stays intact; older clients still work with the new server. New uploads refresh their summaries with saved personal goals. No synthetic preview data is sent to a server.

## Preview

Debug simulator launch arguments `--demo-dashboard --demo-compare` open the synthetic comparison dashboard with all networking and ring/HealthKit ingestion disabled by the existing demo guard. Screenshots are visual acceptance evidence, not real ring or real health data validation.
