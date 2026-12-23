import Fluent
import SQLKit

/// `income_sources` and `essential_expenses`: the money a user has before Budget Service's commitments.
struct CreateIncomeAndExpenses: AsyncMigration {
    var name: String { "002_create_income_and_expenses" }

    func prepare(on database: any Database) async throws {
        try await database.transaction { transaction in
            let sql = transaction as! any SQLDatabase
            try await sql.raw(
                """
                CREATE TABLE income_sources (
                    id UUID PRIMARY KEY,
                    user_id UUID NOT NULL REFERENCES users (id) ON DELETE CASCADE,
                    name TEXT NOT NULL CHECK (char_length(name) BETWEEN 1 AND 100),
                    pay_period TEXT NOT NULL CHECK (pay_period IN ('hourly', 'daily', 'weekly', 'monthly', 'fixed')),
                    rate NUMERIC(12, 2) NOT NULL CHECK (rate > 0),
                    units_per_week NUMERIC(5, 2),
                    is_regular BOOLEAN NOT NULL DEFAULT true,
                    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
                    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
                    -- Hours or days a week exist for hourly and daily pay, and only for them. coalesce: a CHECK passes on NULL.
                    CONSTRAINT income_sources_units_check CHECK (
                        CASE pay_period
                            WHEN 'hourly' THEN coalesce(units_per_week > 0 AND units_per_week <= 168, false)
                            WHEN 'daily' THEN coalesce(units_per_week > 0 AND units_per_week <= 7, false)
                            ELSE units_per_week IS NULL
                        END
                    )
                )
                """
            ).run()
            // Serves the list (oldest first) and the sum behind /users/me/baseline, both by user.
            try await sql.raw("CREATE INDEX income_sources_user_created_idx ON income_sources (user_id, created_at, id)").run()
            try await sql.raw(
                """
                CREATE TABLE essential_expenses (
                    user_id UUID NOT NULL REFERENCES users (id) ON DELETE CASCADE,
                    category TEXT NOT NULL CHECK (category IN ('rent', 'food', 'utilities', 'transport')),
                    amount NUMERIC(12, 2) NOT NULL CHECK (amount >= 0),
                    PRIMARY KEY (user_id, category)
                )
                """
            ).run()
        }
    }

    func revert(on database: any Database) async throws {
        try await (database as! any SQLDatabase).raw("DROP TABLE essential_expenses, income_sources").run()
    }
}
