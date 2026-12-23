import Logging
import PostgresMigrations
import PostgresNIO

/// Tells every running instance to drop a user's cached summary (`SummaryChangeListener`).
/// A trigger rather than a call in the repositories: PostgreSQL delivers the notification on commit only, so a new write path
/// cannot forget it and a rolled back write does not send it. Contributions update `goals`, so they are covered too.
struct NotifySummaryChanged: DatabaseMigration {
    let name = "003_notify_summary_changed"

    private static let tables = ["subscriptions", "debts", "goals"]

    func apply(connection: PostgresConnection, logger: Logger) async throws {
        let function = """
            CREATE FUNCTION notify_summary_changed() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                PERFORM pg_notify('summary_changed', json_build_object(
                    'userId', COALESCE(NEW.user_id, OLD.user_id),
                    'writer', current_setting('application_name'))::text);
                RETURN NULL;
            END
            $$
            """
        let triggers = Self.tables.map {
            "CREATE TRIGGER \($0)_summary_changed AFTER INSERT OR UPDATE OR DELETE ON \($0) FOR EACH ROW EXECUTE FUNCTION notify_summary_changed()"
        }
        try await connection.run([function] + triggers, logger: logger)
    }

    func revert(connection: PostgresConnection, logger: Logger) async throws {
        let triggers = Self.tables.map { "DROP TRIGGER \($0)_summary_changed ON \($0)" }
        try await connection.run(triggers + ["DROP FUNCTION notify_summary_changed()"], logger: logger)
    }
}
