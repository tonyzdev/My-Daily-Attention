import Foundation
import GRDB

/// Three-layer schema, designed for M5 from day one.
///
/// 1. Raw layer (append-only, enforced by triggers): entries, activity_segments, screenshots,
///    screenshot_purges, subtitle_batches, llm_calls, derivations, sphere_events.
/// 2. Derived layer: every row carries a `derivation_id`; a newer derivation supersedes an
///    older one for the same scope, the old rows are kept so history can be recomputed/compared.
/// 3. Memory layer: spheres, next_steps, profile_facts, daydream_reports.
///
/// Infrastructure: jobs (persistent priority queue), trigger_state (scheduler), settings.
public enum Schema {
    /// Tables that may only ever receive INSERTs.
    public static let appendOnlyTables = [
        "entries", "activity_segments", "screenshots", "screenshot_purges",
        "subtitle_batches", "llm_calls", "derivations", "sphere_events",
    ]

    public static func migrator() -> DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1_three_layers") { db in
            // MARK: Raw layer
            try db.execute(sql: """
            CREATE TABLE entries (
                id TEXT PRIMARY KEY,
                created_at REAL NOT NULL,
                kind TEXT NOT NULL CHECK (kind IN ('text','link','image')),
                text TEXT,
                url TEXT,
                image_path TEXT,
                source TEXT NOT NULL DEFAULT 'paste'
            );
            CREATE INDEX entries_created ON entries(created_at);

            CREATE TABLE activity_segments (
                id TEXT PRIMARY KEY,
                start_at REAL NOT NULL,
                end_at REAL NOT NULL,
                app_bundle_id TEXT,
                app_name TEXT,
                window_title TEXT,
                url TEXT,
                tab_title TEXT,
                event TEXT,              -- e.g. 'app_switch', 'space_switch', 'title_change', 'idle'
                idle_seconds REAL,
                extra TEXT               -- JSON
            );
            CREATE INDEX activity_segments_start ON activity_segments(start_at);

            CREATE TABLE screenshots (
                id TEXT PRIMARY KEY,
                captured_at REAL NOT NULL,
                path TEXT,
                width INTEGER, height INTEGER,
                phash TEXT,
                duplicate_of TEXT,
                ocr_text TEXT,
                app_bundle_id TEXT,
                segment_id TEXT
            );
            CREATE INDEX screenshots_captured ON screenshots(captured_at);

            -- Original image deletion is itself an appended fact (raw rows never change).
            CREATE TABLE screenshot_purges (
                screenshot_id TEXT PRIMARY KEY REFERENCES screenshots(id),
                purged_at REAL NOT NULL
            );

            CREATE TABLE subtitle_batches (
                id TEXT PRIMARY KEY,
                created_at REAL NOT NULL,
                range_start REAL NOT NULL,
                range_end REAL NOT NULL,
                text TEXT NOT NULL,
                segment_ids TEXT NOT NULL,     -- JSON array
                screenshot_ids TEXT NOT NULL   -- JSON array
            );
            CREATE INDEX subtitle_batches_range ON subtitle_batches(range_start);

            -- Every LLM call (input, output, model, duration, prompt version). Archive of the
            -- decision process; files with the same content live in archive_dir.
            CREATE TABLE llm_calls (
                id TEXT PRIMARY KEY,
                task_name TEXT NOT NULL,
                prompt_version TEXT NOT NULL,
                tier TEXT NOT NULL,
                backend TEXT NOT NULL,
                model TEXT NOT NULL,
                reasoning_effort TEXT NOT NULL,
                web_search INTEGER NOT NULL,
                image_count INTEGER NOT NULL,
                job_id INTEGER,
                started_at REAL NOT NULL,
                finished_at REAL NOT NULL,
                duration_ms INTEGER NOT NULL,
                status TEXT NOT NULL CHECK (status IN ('ok','error')),
                input_json TEXT NOT NULL,
                prompt_text TEXT NOT NULL,
                output_json TEXT,
                error TEXT,
                archive_dir TEXT
            );
            CREATE INDEX llm_calls_started ON llm_calls(started_at);

            -- MARK: Derived layer
            CREATE TABLE derivations (
                id TEXT PRIMARY KEY,
                kind TEXT NOT NULL,             -- 'entry_tidy','attribution','plan','daily_stats',...
                producer TEXT NOT NULL CHECK (producer IN ('rule','ai_quick','daydream','user')),
                prompt_version TEXT,
                llm_call_id TEXT REFERENCES llm_calls(id),
                scope_start REAL,
                scope_end REAL,
                created_at REAL NOT NULL,
                note TEXT
            );
            CREATE INDEX derivations_kind_scope ON derivations(kind, scope_start, scope_end);

            CREATE TABLE entry_tidies (
                id TEXT PRIMARY KEY,
                derivation_id TEXT NOT NULL REFERENCES derivations(id),
                entry_id TEXT NOT NULL REFERENCES entries(id),
                sphere_id TEXT,
                proposed_sphere_name TEXT,
                material_type TEXT,
                title TEXT,
                summary TEXT,
                next_step TEXT,
                tags TEXT                        -- JSON array
            );
            CREATE INDEX entry_tidies_entry ON entry_tidies(entry_id);

            CREATE TABLE attributed_runs (
                id TEXT PRIMARY KEY,
                derivation_id TEXT NOT NULL REFERENCES derivations(id),
                start_at REAL NOT NULL,
                end_at REAL NOT NULL,
                sphere_id TEXT,
                is_switch INTEGER NOT NULL DEFAULT 0,
                label TEXT,
                segment_ids TEXT                 -- JSON array of raw activity_segments ids
            );
            CREATE INDEX attributed_runs_deriv ON attributed_runs(derivation_id, start_at);

            CREATE TABLE plan_blocks (
                id TEXT PRIMARY KEY,
                derivation_id TEXT NOT NULL REFERENCES derivations(id),
                day TEXT NOT NULL,               -- yyyy-MM-dd, Asia/Shanghai
                start_at REAL NOT NULL,
                end_at REAL NOT NULL,
                sphere_id TEXT,
                source TEXT NOT NULL CHECK (source IN ('ai_quick','daydream','user')),
                title TEXT,
                is_focus INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX plan_blocks_day ON plan_blocks(day, derivation_id);

            CREATE TABLE daily_stats (
                id TEXT PRIMARY KEY,
                derivation_id TEXT NOT NULL REFERENCES derivations(id),
                day TEXT NOT NULL,
                sphere_id TEXT,
                metric TEXT NOT NULL,
                value REAL NOT NULL
            );
            CREATE INDEX daily_stats_day ON daily_stats(day, derivation_id);

            -- MARK: Memory layer
            CREATE TABLE spheres (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                status TEXT NOT NULL CHECK (status IN ('proposed','active','shelved','archived')),
                slot INTEGER,                    -- 0..2 for active spheres
                color TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                confirmed_at REAL,
                shelved_unseen INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE sphere_events (
                id TEXT PRIMARY KEY,
                sphere_id TEXT NOT NULL,
                at REAL NOT NULL,
                event TEXT NOT NULL,             -- proposed/confirmed/renamed/activated/shelved/...
                payload TEXT
            );

            CREATE TABLE next_steps (
                id TEXT PRIMARY KEY,
                sphere_id TEXT REFERENCES spheres(id),
                text TEXT NOT NULL,
                created_at REAL NOT NULL,
                done_at REAL,
                source_entry_id TEXT REFERENCES entries(id)
            );

            CREATE TABLE profile_facts (
                id TEXT PRIMARY KEY,
                statement TEXT NOT NULL,
                confidence REAL NOT NULL,
                evidence TEXT NOT NULL,          -- JSON: [{table, id}] pointing into raw layer
                derivation_id TEXT REFERENCES derivations(id),
                created_at REAL NOT NULL,
                superseded_by TEXT
            );

            CREATE TABLE daydream_reports (
                id TEXT PRIMARY KEY,
                day TEXT NOT NULL,
                derivation_id TEXT REFERENCES derivations(id),
                created_at REAL NOT NULL,
                report_json TEXT NOT NULL,
                shown_at REAL
            );

            -- MARK: Infrastructure
            CREATE TABLE jobs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                kind TEXT NOT NULL,
                priority INTEGER NOT NULL,
                payload TEXT NOT NULL,
                status TEXT NOT NULL CHECK (status IN ('queued','running','done','failed')),
                attempts INTEGER NOT NULL DEFAULT 0,
                max_attempts INTEGER NOT NULL DEFAULT 3,
                not_before REAL NOT NULL,
                dedupe_key TEXT,
                needs_llm INTEGER NOT NULL DEFAULT 1,
                created_at REAL NOT NULL,
                started_at REAL,
                finished_at REAL,
                error TEXT,
                result TEXT
            );
            CREATE INDEX jobs_pick ON jobs(status, priority DESC, id);
            CREATE UNIQUE INDEX jobs_dedupe ON jobs(dedupe_key) WHERE status IN ('queued','running') AND dedupe_key IS NOT NULL;

            CREATE TABLE trigger_state (
                trigger_id TEXT PRIMARY KEY,
                last_fired_at REAL,
                pending_since REAL,
                last_event_at REAL
            );

            CREATE TABLE settings (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """)

            for table in appendOnlyTables {
                try db.execute(sql: """
                CREATE TRIGGER \(table)_no_update BEFORE UPDATE ON \(table)
                BEGIN SELECT RAISE(ABORT, 'append-only table: \(table)'); END;
                CREATE TRIGGER \(table)_no_delete BEFORE DELETE ON \(table)
                BEGIN SELECT RAISE(ABORT, 'append-only table: \(table)'); END;
                """)
            }
        }
        m.registerMigration("v2_dedupe_queued_only") { db in
            try db.execute(sql: """
            DROP INDEX jobs_dedupe;
            CREATE UNIQUE INDEX jobs_dedupe ON jobs(dedupe_key) WHERE status = 'queued' AND dedupe_key IS NOT NULL;
            """)
        }
        m.registerMigration("v3_keyframe_notes") { db in
            try db.execute(sql: """
            CREATE TABLE keyframe_notes (
                id TEXT PRIMARY KEY,
                derivation_id TEXT NOT NULL REFERENCES derivations(id),
                screenshot_id TEXT NOT NULL REFERENCES screenshots(id),
                reason TEXT NOT NULL,
                run_start REAL, run_end REAL,
                description TEXT, content_kind TEXT, sphere_id TEXT, confidence REAL
            );
            CREATE INDEX keyframe_notes_shot ON keyframe_notes(screenshot_id);
            """)
        }
        // M5: daydream runs (mutable status, infra), their step outputs and the user's answers (append-only).
        m.registerMigration("v4_daydream") { db in
            try db.execute(sql: """
            CREATE TABLE daydream_runs (
                id TEXT PRIMARY KEY,
                day TEXT NOT NULL,
                trigger TEXT NOT NULL CHECK (trigger IN ('auto','manual')),
                scope_start REAL NOT NULL,
                scope_end REAL NOT NULL,
                started_at REAL NOT NULL,
                finished_at REAL,
                status TEXT NOT NULL CHECK (status IN ('running','done','failed')),
                current_step TEXT,
                error TEXT,
                report_id TEXT
            );
            CREATE INDEX daydream_runs_day ON daydream_runs(day);

            CREATE TABLE daydream_steps (
                id TEXT PRIMARY KEY,
                run_id TEXT NOT NULL REFERENCES daydream_runs(id),
                step TEXT NOT NULL,
                created_at REAL NOT NULL,
                duration_ms INTEGER NOT NULL,
                llm_call_ids TEXT NOT NULL,     -- JSON array
                output_json TEXT NOT NULL
            );
            CREATE UNIQUE INDEX daydream_steps_run_step ON daydream_steps(run_id, step);

            CREATE TABLE daydream_answers (
                id TEXT PRIMARY KEY,
                report_id TEXT NOT NULL REFERENCES daydream_reports(id),
                question TEXT NOT NULL,
                answer TEXT NOT NULL,
                created_at REAL NOT NULL
            );
            """)
            for table in ["daydream_steps", "daydream_answers"] {
                try db.execute(sql: """
                    CREATE TRIGGER \(table)_no_update BEFORE UPDATE ON \(table)
                    BEGIN SELECT RAISE(ABORT, 'append-only table: \(table)'); END;
                    CREATE TRIGGER \(table)_no_delete BEFORE DELETE ON \(table)
                    BEGIN SELECT RAISE(ABORT, 'append-only table: \(table)'); END;
                    """)
            }
        }
        // Completion: a step remembers which pasted entry said it was done; a line can be completed (archived
        // with completed_at); "is this line over?" questions live in sphere_checks until the user answers.
        m.registerMigration("v5_completion") { db in
            try db.execute(sql: """
            ALTER TABLE next_steps ADD COLUMN done_entry_id TEXT;
            ALTER TABLE spheres ADD COLUMN completed_at REAL;
            CREATE TABLE sphere_checks (
                id TEXT PRIMARY KEY,
                sphere_id TEXT NOT NULL REFERENCES spheres(id),
                kind TEXT NOT NULL CHECK (kind IN ('said_done','maybe_done','stale')),
                evidence TEXT NOT NULL,
                source TEXT NOT NULL,            -- entry:<id> / daydream:<run id>
                created_at REAL NOT NULL,
                resolved_at REAL,
                resolution TEXT                  -- completed / shelved / ongoing / waiting
            );
            CREATE INDEX sphere_checks_open ON sphere_checks(resolved_at);
            """)
        }
        m.registerMigration("v6_plan_step") { db in
            // The next step a plan block was scheduled for (nil = a time box such as "集中回消息").
            try db.execute(sql: "ALTER TABLE plan_blocks ADD COLUMN next_step_id TEXT")
        }
        m.registerMigration("v7_shot_window") { db in
            // The front window when the screenshot was taken, so it can be matched to the segment by title.
            // New columns only; existing rows stay as they are (NULL = match by time).
            try db.execute(sql: """
                ALTER TABLE screenshots ADD COLUMN app_name TEXT;
                ALTER TABLE screenshots ADD COLUMN window_title TEXT;
                """)
        }
        m.registerMigration("v8_intents") { db in
            // A paste is tagged with what it is for (todo / remind / note / question …), not just a line.
            // Pastes with no clear line wait in the inbox until filed (entry_filings; entries stay append-only).
            try db.execute(sql: """
                ALTER TABLE entry_tidies ADD COLUMN intents TEXT;     -- JSON array
                ALTER TABLE entry_tidies ADD COLUMN answer TEXT;      -- reply to a question
                CREATE TABLE entry_filings (
                    entry_id TEXT PRIMARY KEY REFERENCES entries(id),
                    filed_at REAL NOT NULL
                );
                CREATE TABLE reminders (
                    id TEXT PRIMARY KEY,
                    entry_id TEXT REFERENCES entries(id),
                    kind TEXT NOT NULL CHECK (kind IN ('remind','deadline')),
                    text TEXT NOT NULL,
                    due_at REAL NOT NULL,          -- remind: when to notify; deadline: when it is due
                    sphere_id TEXT,
                    created_at REAL NOT NULL,
                    notified_at REAL,
                    cancelled_at REAL
                );
                CREATE UNIQUE INDEX reminders_entry_kind ON reminders(entry_id, kind);
                CREATE INDEX reminders_due ON reminders(due_at);
                """)
            // Earlier pastes were all filed to a line already: start with an empty inbox.
            try db.execute(sql: "INSERT INTO entry_filings (entry_id, filed_at) SELECT id, created_at FROM entries")
        }
        m.registerMigration("v9_line_claims") { db in
            // "Earlier time may belong to this new line": one check per line activation. Status changes as the
            // user answers; the claim itself is an attribution derivation (note "claim:<sphere>") that only counts
            // while its row says claimed. `items` lists every stretch that was checked, so none is asked twice.
            try db.execute(sql: """
                CREATE TABLE line_claims (
                    id TEXT PRIMARY KEY,
                    sphere_id TEXT NOT NULL REFERENCES spheres(id),
                    created_at REAL NOT NULL,
                    llm_call_id TEXT REFERENCES llm_calls(id),
                    window_start REAL NOT NULL,
                    window_end REAL NOT NULL,
                    items TEXT NOT NULL,              -- JSON [ClaimItem]
                    status TEXT NOT NULL CHECK (status IN ('suggested','claimed','dismissed','empty')),
                    resolved_at REAL,
                    derivation_id TEXT REFERENCES derivations(id)
                );
                CREATE INDEX line_claims_sphere ON line_claims(sphere_id, created_at);
                """)
        }
        m.registerMigration("v10_waking_periods") { db in
            // "A day" = a waking period (wake → next wake). Only frozen periods are stored (the open tail is computed
            // live from activity_segments); each freeze is one 'waking_periods' derivation (producer rule).
            try db.execute(sql: """
                CREATE TABLE waking_periods (
                    id TEXT PRIMARY KEY,
                    derivation_id TEXT NOT NULL REFERENCES derivations(id),
                    day TEXT NOT NULL,                -- label yyyy-MM-dd
                    start_at REAL NOT NULL,           -- wake
                    end_at REAL NOT NULL,             -- next wake
                    sleep_start REAL NOT NULL,        -- when the closing sleep began
                    fallback INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX waking_periods_start ON waking_periods(start_at);
                CREATE TRIGGER waking_periods_no_update BEFORE UPDATE ON waking_periods
                BEGIN SELECT RAISE(ABORT, 'append-only table: waking_periods'); END;
                CREATE TRIGGER waking_periods_no_delete BEFORE DELETE ON waking_periods
                BEGIN SELECT RAISE(ABORT, 'append-only table: waking_periods'); END;
                """)
        }
        m.registerMigration("v11_stated_status") { db in
            // What the user said about their own state (a `log` paste: "要去睡了", "出门，6 点回来"). Append-only; the
            // expiry is set on this Mac, and whether it still stands is judged against the record when read.
            try db.execute(sql: """
                CREATE TABLE stated_status (
                    id TEXT PRIMARY KEY,
                    entry_id TEXT REFERENCES entries(id),
                    derivation_id TEXT REFERENCES derivations(id),
                    kind TEXT NOT NULL CHECK (kind IN ('sleep','away','busy','doing','back','other')),
                    text TEXT NOT NULL,
                    sphere_id TEXT,
                    said_at REAL NOT NULL,
                    until_at REAL,
                    expires_at REAL NOT NULL
                );
                CREATE INDEX stated_status_said ON stated_status(said_at);
                CREATE UNIQUE INDEX stated_status_entry ON stated_status(entry_id);
                CREATE TRIGGER stated_status_no_update BEFORE UPDATE ON stated_status
                BEGIN SELECT RAISE(ABORT, 'append-only table: stated_status'); END;
                CREATE TRIGGER stated_status_no_delete BEFORE DELETE ON stated_status
                BEGIN SELECT RAISE(ABORT, 'append-only table: stated_status'); END;
                """)
        }
        m.registerMigration("v12_plan_block_acks") { db in
            // The user said yes to an AI focus block (开始专注) or to a whole plan (saw the morning report that carried it).
            try db.execute(sql: """
                CREATE TABLE plan_block_acks (
                    id TEXT PRIMARY KEY,
                    block_id TEXT REFERENCES plan_blocks(id),
                    derivation_id TEXT REFERENCES derivations(id),
                    kind TEXT NOT NULL CHECK (kind IN ('start','report_seen')),
                    at REAL NOT NULL,
                    CHECK (block_id IS NOT NULL OR derivation_id IS NOT NULL)
                );
                CREATE UNIQUE INDEX plan_block_acks_block ON plan_block_acks(block_id, kind) WHERE block_id IS NOT NULL;
                CREATE UNIQUE INDEX plan_block_acks_plan ON plan_block_acks(derivation_id, kind) WHERE derivation_id IS NOT NULL;
                """)
        }
        m.registerMigration("v13_reminder_triggers") { db in
            // A reminder can hang on a state or event instead of a clock time. Old rows are clock reminders ('at').
            // due_at stays NOT NULL: for conditional triggers it is when the reminder was made (display/order only).
            try db.execute(sql: """
                ALTER TABLE reminders ADD COLUMN trigger TEXT NOT NULL DEFAULT 'at'
                    CHECK (trigger IN ('at','on_return','after_wake','after_block'));
                ALTER TABLE reminders ADD COLUMN delay_min INTEGER;
                ALTER TABLE reminders ADD COLUMN not_before REAL;
                ALTER TABLE reminders ADD COLUMN block_id TEXT;
                ALTER TABLE reminders ADD COLUMN held_reason TEXT;
                """)
        }
        m.registerMigration("v14_todo_schedule") { db in
            // Every open to-do is on the list, with or without a line. The secretary may suggest a time for it
            // (plan_blocks.suggested + reason); when it can't, when_hint keeps the rough "when" for the next re-plan.
            // hint_by: 'ai' (from the paste) or 'user' (改时间). dropped_at: the user said 不做.
            try db.execute(sql: """
                ALTER TABLE next_steps ADD COLUMN estimate_min INTEGER;
                ALTER TABLE next_steps ADD COLUMN when_hint TEXT;
                ALTER TABLE next_steps ADD COLUMN hint_by TEXT;
                ALTER TABLE next_steps ADD COLUMN hint_at REAL;
                ALTER TABLE next_steps ADD COLUMN dropped_at REAL;
                ALTER TABLE plan_blocks ADD COLUMN suggested INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE plan_blocks ADD COLUMN reason TEXT;
                """)
        }
        m.registerMigration("v15_stated_status_retidy") { db in
            // A re-tidy of an entry states its status again: rows stay append-only, the newest tidy's row is the one
            // that counts (SecretaryState reads it), so one entry may now have several rows.
            try db.execute(sql: """
                DROP INDEX stated_status_entry;
                CREATE INDEX stated_status_entry ON stated_status(entry_id);
                """)
        }
        m.registerMigration("v16_profile_fact_source") { db in
            // What the user said about themself ('stated': from a paste, or written in by hand with no derivation) vs a tendency the review saw ('observed').
            // evidence_days: separate waking periods the observed tendency was seen in (grows along its supersede chain).
            try db.execute(sql: """
                ALTER TABLE profile_facts ADD COLUMN source TEXT NOT NULL DEFAULT 'observed';
                ALTER TABLE profile_facts ADD COLUMN evidence_days INTEGER NOT NULL DEFAULT 1;
                UPDATE profile_facts SET source = 'stated'
                  WHERE derivation_id IS NULL OR derivation_id IN (SELECT id FROM derivations WHERE kind = 'entry_tidy');
                """)
        }
        m.registerMigration("v17_explicit_choices") { db in
            // Legacy "start" was also generated by replanning. Only an in-progress start
            // could have come from the old widget. report_seen never implies consent.
            try db.execute(sql: """
                CREATE TABLE plan_choices (
                    block_id TEXT PRIMARY KEY REFERENCES plan_blocks(id),
                    accepted INTEGER NOT NULL, at REAL NOT NULL
                );
                INSERT INTO plan_choices SELECT p.id, 1, a.at FROM plan_block_acks a
                  JOIN plan_blocks p ON p.id=a.block_id WHERE a.kind='start'
                  AND a.at >= p.start_at AND a.at < p.end_at;
                CREATE TABLE undone_corrections (batch TEXT PRIMARY KEY);
                CREATE INDEX plan_blocks_start_title ON plan_blocks(start_at,title);
                CREATE TABLE private_apps (name TEXT PRIMARY KEY, excluded INTEGER NOT NULL);
                CREATE TABLE project_briefs (
                    sphere_id TEXT PRIMARY KEY REFERENCES spheres(id),
                    goal TEXT NOT NULL, waiting TEXT NOT NULL, updated_at REAL NOT NULL
                );
                """)
        }
        m.registerMigration("v18_project_history") { db in
            try db.execute(sql: """
                CREATE TABLE project_folders (
                    path TEXT PRIMARY KEY, sphere_id TEXT NOT NULL REFERENCES spheres(id), linked_at REAL NOT NULL
                );
                CREATE TABLE project_history (
                    id TEXT PRIMARY KEY, sphere_id TEXT NOT NULL REFERENCES spheres(id),
                    kind TEXT NOT NULL, body TEXT NOT NULL, at REAL NOT NULL, origin TEXT,
                    retired_at REAL
                );
                CREATE INDEX history_by_sphere ON project_history(sphere_id,at DESC);
                CREATE TABLE agent_notices (
                    event TEXT PRIMARY KEY, sphere_id TEXT NOT NULL REFERENCES spheres(id),
                    shown REAL, deferred REAL, acknowledged REAL
                );
                INSERT INTO project_history(id,sphere_id,kind,body,at)
                    SELECT lower(hex(randomblob(16))),sphere_id,'goal',goal,updated_at FROM project_briefs WHERE goal<>'';
                INSERT INTO project_history(id,sphere_id,kind,body,at)
                    SELECT lower(hex(randomblob(16))),sphere_id,'waiting',waiting,updated_at FROM project_briefs WHERE waiting<>'';
                """)
        }
        m.registerMigration("v19_activity_end") { db in
            // The latest end and recent presence lookups cannot seek by start_at.
            try db.execute(sql: "CREATE INDEX activity_segments_end ON activity_segments(end_at)")
        }
        m.registerMigration("v20_todo_intents") { db in
            try db.execute(sql: """
                ALTER TABLE entry_tidies ADD COLUMN correction TEXT;
                CREATE TABLE todo_intents (
                    step TEXT PRIMARY KEY REFERENCES next_steps(id) ON DELETE CASCADE,
                    revision TEXT NOT NULL, raw TEXT NOT NULL, said REAL NOT NULL,
                    history TEXT NOT NULL DEFAULT '[]', state TEXT NOT NULL DEFAULT 'pending',
                    explanation TEXT, review REAL, dependency TEXT
                );
                INSERT INTO todo_intents(step,revision,raw,said)
                  SELECT id,lower(hex(randomblob(16))),when_hint,hint_at FROM next_steps
                  WHERE hint_by='user' AND hint_at IS NOT NULL AND when_hint IS NOT NULL
                  AND done_at IS NULL AND dropped_at IS NULL;
                """)
        }
        m.registerMigration("v21_verify_manual_timing") { db in
            // Old manual decisions never had a second opinion. Keep them blocked during review.
            try db.execute(sql: """
                UPDATE todo_intents SET state='verify',revision=lower(hex(randomblob(16)))
                WHERE state='manual' AND step IN (
                    SELECT id FROM next_steps WHERE done_at IS NULL AND dropped_at IS NULL)
                """)
        }
        m.registerMigration("v22_delegations") { db in
            try db.execute(sql: """
              CREATE TABLE sky_links(
                id TEXT PRIMARY KEY, source TEXT NOT NULL, revision TEXT NOT NULL, born REAL NOT NULL,
                line TEXT REFERENCES spheres(id), temporary TEXT, manual INTEGER NOT NULL DEFAULT 0,
                reviewed INTEGER NOT NULL DEFAULT 0, visible INTEGER NOT NULL DEFAULT 1
              );
              CREATE TABLE sky_events(source TEXT NOT NULL, at REAL NOT NULL, task TEXT, PRIMARY KEY(source,at));
              """)
        }
        m.registerMigration("v23_sphere_parent") { db in
            try db.execute(sql: """
                ALTER TABLE spheres ADD COLUMN parent_id TEXT REFERENCES spheres(id) CHECK(parent_id <> id);
                CREATE INDEX spheres_parent ON spheres(parent_id) WHERE parent_id IS NOT NULL;
                """)
        }
        m.registerMigration("v24_project_matter_links") { db in
            try db.execute(sql: """
                CREATE TABLE project_matter_links(
                    line TEXT NOT NULL REFERENCES spheres(id), evidence TEXT NOT NULL,
                    matter TEXT NOT NULL, PRIMARY KEY(line,evidence)
                );
                """)
        }
        m.registerMigration("v25_project_recall") { db in
            try db.execute(sql: """
                CREATE TABLE project_recall(
                    key TEXT PRIMARY KEY, line TEXT NOT NULL REFERENCES spheres(id) ON DELETE CASCADE,
                    sky TEXT REFERENCES sky_links(id) ON DELETE CASCADE,
                    at REAL NOT NULL, focus TEXT, payload TEXT, note_id TEXT,
                    CHECK(focus IS NULL OR (length(focus) BETWEEN 1 AND 32 AND payload IS NOT NULL))
                );
                CREATE INDEX recall_by_line ON project_recall(line, at DESC);
                CREATE TRIGGER recall_note_retired AFTER UPDATE OF retired_at ON project_history
                WHEN NEW.retired_at IS NOT NULL
                BEGIN DELETE FROM project_recall WHERE note_id=OLD.id AND payload IS NOT NULL; END;
                CREATE TRIGGER recall_sky_changed AFTER UPDATE OF line,revision,visible ON sky_links
                WHEN OLD.line IS NOT NEW.line OR OLD.revision != NEW.revision OR NEW.visible=0
                BEGIN DELETE FROM project_recall WHERE sky=OLD.id AND payload IS NOT NULL; END;
                """)
        }
        m.registerMigration("v26_follow_ups") { db in
            try db.execute(sql: """
                CREATE TABLE follow_ups(
                    step TEXT PRIMARY KEY REFERENCES next_steps(id) ON DELETE CASCADE,
                    payload TEXT NOT NULL, reminder TEXT REFERENCES reminders(id)
                );
                CREATE TRIGGER follow_closed AFTER UPDATE OF done_at,dropped_at ON next_steps
                WHEN NEW.done_at IS NOT NULL OR NEW.dropped_at IS NOT NULL
                BEGIN
                  UPDATE reminders SET cancelled_at=coalesce(NEW.done_at,NEW.dropped_at)
                  WHERE id=(SELECT reminder FROM follow_ups WHERE step=NEW.id) AND cancelled_at IS NULL;
                END;
                CREATE TRIGGER follow_archived AFTER UPDATE OF status ON spheres
                WHEN NEW.status='archived'
                BEGIN
                  UPDATE reminders SET cancelled_at=coalesce(NEW.completed_at,unixepoch())
                  WHERE cancelled_at IS NULL AND id IN (
                    SELECT f.reminder FROM follow_ups f JOIN next_steps n ON n.id=f.step WHERE n.sphere_id=NEW.id
                  );
                END;
                CREATE TRIGGER follow_removed BEFORE DELETE ON follow_ups
                WHEN OLD.reminder IS NOT NULL
                BEGIN
                  UPDATE reminders SET cancelled_at=unixepoch() WHERE id=OLD.reminder AND cancelled_at IS NULL;
                END;
                """)
        }
        m.registerMigration("v27_conversation_reviews") { db in
            try db.execute(sql: """
                CREATE TABLE conversation_reviews(
                  line TEXT PRIMARY KEY REFERENCES spheres(id) ON DELETE CASCADE,
                  revision TEXT NOT NULL, payload TEXT NOT NULL, at REAL NOT NULL);
                CREATE TABLE conversation_decisions(id TEXT PRIMARY KEY, at REAL NOT NULL);
                CREATE TRIGGER forget_conversation_review AFTER DELETE ON project_folders
                BEGIN DELETE FROM conversation_reviews WHERE line=OLD.sphere_id; END;
                """)
        }
        m.registerMigration("v28_conversation_cursors") { db in
            try db.execute(sql: """
                CREATE TABLE conversation_cursors(id TEXT PRIMARY KEY, line TEXT NOT NULL REFERENCES spheres(id) ON DELETE CASCADE, payload TEXT NOT NULL, updated REAL NOT NULL);
                CREATE TRIGGER forget_conversation_cursor AFTER DELETE ON project_folders
                BEGIN DELETE FROM conversation_cursors WHERE line=OLD.sphere_id; END;
                """)
        }
        m.registerMigration("v29_commitment_reviews") { db in
            try db.execute(sql: "CREATE TABLE commitment_reviews(step TEXT PRIMARY KEY REFERENCES next_steps(id) ON DELETE CASCADE, until_at REAL NOT NULL)")
        }
        return m
    }
}
