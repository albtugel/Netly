# Схема данных Netly

СУБД: PostgreSQL 16, у каждого сервиса своя база: `netly_profile` у Profile Service и `netly_budget` у Budget Service. Схемы описаны миграциями ([Profile](../services/profile-service/Sources/App/Migrations), [Budget](../services/budget-service/Sources/App/Database/Migrations)), вручную через SQL-консоль ничего не меняется.

## ER-диаграмма

![ER-диаграмма netly_profile и netly_budget](er-diagram.png)

Исходник диаграммы, который GitHub отображает и как текст:

```mermaid
erDiagram
    users ||--o{ income_sources : "user_id (FK)"
    users ||--o{ essential_expenses : "user_id (FK)"
    users ||..o{ subscriptions : "user_id (без FK)"
    users ||..o{ debts : "user_id (без FK)"
    users ||..o{ goals : "user_id (без FK)"
    goals ||--o{ goal_contributions : "goal_id (FK)"

    users {
        uuid id PK "передается в JWT как sub"
        text email "NOT NULL; UNIQUE; логин"
        text password_hash "NOT NULL; bcrypt-хеш, не сам пароль"
        text role "NOT NULL; DEFAULT user; user | admin"
        timestamptz created_at "NOT NULL; DEFAULT now(); дата регистрации"
    }

    income_sources {
        uuid id PK
        uuid user_id FK "NOT NULL; REFERENCES users(id) ON DELETE CASCADE"
        text name "NOT NULL; 1-100 символов"
        text pay_period "NOT NULL; hourly | daily | weekly | monthly | fixed"
        numeric rate "NOT NULL; NUMERIC(12,2); > 0"
        numeric units_per_week "NULL; часы или дни в неделю, только для hourly и daily"
        boolean is_regular "NOT NULL; DEFAULT true"
        timestamptz created_at "NOT NULL; DEFAULT now()"
        timestamptz updated_at "NOT NULL; DEFAULT now()"
    }

    essential_expenses {
        uuid user_id PK,FK "NOT NULL; REFERENCES users(id) ON DELETE CASCADE"
        text category PK "NOT NULL; rent | food | utilities | transport"
        numeric amount "NOT NULL; NUMERIC(12,2); >= 0"
    }

    subscriptions {
        uuid id PK
        uuid user_id "NOT NULL; ссылка на users.id без FK"
        text name "NOT NULL; 1-100 символов; UK (user_id, lower(name))"
        numeric price "NOT NULL; NUMERIC(12,2); > 0"
        text billing_cycle "NOT NULL; weekly | monthly | quarterly | yearly"
        date next_charge_date "NOT NULL"
        timestamptz created_at "NOT NULL; DEFAULT now()"
        timestamptz updated_at "NOT NULL; DEFAULT now()"
    }

    debts {
        uuid id PK
        uuid user_id "NOT NULL; ссылка на users.id без FK"
        text creditor "NOT NULL; 1-100 символов"
        numeric amount "NOT NULL; NUMERIC(12,2); > 0"
        date due_date "NOT NULL"
        timestamptz created_at "NOT NULL; DEFAULT now()"
        timestamptz updated_at "NOT NULL; DEFAULT now()"
    }

    goals {
        uuid id PK
        uuid user_id "NOT NULL; ссылка на users.id без FK"
        text name "NOT NULL; 1-100 символов"
        numeric target_amount "NOT NULL; NUMERIC(12,2); > 0"
        numeric saved_amount "NOT NULL; DEFAULT 0; 0 .. target_amount"
        date target_date "NOT NULL"
        integer priority "NOT NULL; 1-10"
        text status "NOT NULL; DEFAULT active; active | completed | archived"
        timestamptz created_at "NOT NULL; DEFAULT now()"
        timestamptz updated_at "NOT NULL; DEFAULT now()"
    }

    goal_contributions {
        uuid id PK
        uuid goal_id FK "NOT NULL; REFERENCES goals(id) ON DELETE CASCADE"
        numeric amount "NOT NULL; NUMERIC(12,2); > 0"
        text note "NULL; до 200 символов"
        timestamptz created_at "NOT NULL; DEFAULT now()"
    }
```

Связь `goals` → `goal_contributions` — один ко многим: у цели может быть сколько угодно пополнений, каждое пополнение принадлежит ровно одной цели. В базе Profile Service внешними ключами связаны `income_sources` и `essential_expenses` с `users`: они удаляются вместе с аккаунтом.

`user_id` в `subscriptions`, `debts` и `goals` ссылается на пользователя. Таблица `users` принадлежит Profile Service и хранится в его базе `netly_profile`, а у каждого микросервиса своя база, поэтому на диаграмме `users` — внешняя сущность, а связи с ней нарисованы пунктиром. Внешнего ключа на пользователя нет и быть не может: PostgreSQL не ссылается на таблицы другой базы. `user_id` берётся из поля `sub` подписанного JWT, так что ссылочную целостность между сервисами обеспечивает подпись токена, а не СУБД.

## Связи между таблицами

| Ссылка                        | На что ссылается             | Тип         | Как обеспечивается                                              |
| ----------------------------- | ---------------------------- | ----------- | --------------------------------------------------------------- |
| `goal_contributions.goal_id`  | `goals.id`                   | 1:N, FK     | Внешний ключ `goal_contributions_goal_id_fkey`, ON DELETE CASCADE |
| `subscriptions.user_id`       | `users.id` (Profile Service) | 1:N, без FK | Значение из подписанного JWT; фильтр `user_id` во всех запросах |
| `debts.user_id`               | `users.id` (Profile Service) | 1:N, без FK | То же                                                           |
| `goals.user_id`               | `users.id` (Profile Service) | 1:N, без FK | То же                                                           |

## Таблицы

### `users` — пользователи (Profile Service)

Таблица принадлежит Profile Service и хранится в его базе `netly_profile`, а не в `netly_budget`. Она показана на диаграмме, потому что на неё ссылается `user_id` всех таблиц Budget Service. Создаётся миграцией `001_create_users` Profile Service ([`CreateUsers.swift`](../services/profile-service/Sources/App/Migrations/CreateUsers.swift)).

| Поле            | Тип           | Ограничения                                                          |
| --------------- | ------------- | -------------------------------------------------------------------- |
| `id`            | `UUID`        | PK; передаётся в JWT как `sub`                                       |
| `email`         | `TEXT`        | NOT NULL; `users_email_key` UNIQUE; 3–254 символа, только нижний регистр |
| `password_hash` | `TEXT`        | NOT NULL; bcrypt-хеш (`$2b$12$…`), сам пароль не хранится            |
| `role`          | `TEXT`        | NOT NULL, DEFAULT `user`; `user` или `admin`                          |
| `created_at`    | `TIMESTAMPTZ` | NOT NULL, DEFAULT `now()`; дата регистрации                          |

Email хранится приведённым к нижнему регистру, поэтому обычный UNIQUE не пускает `Alibek@…` и `alibek@…` как два аккаунта. Индекс, который PostgreSQL строит под `users_email_key`, обслуживает и поиск по email при каждом входе.

### `subscriptions` — подписки

Регулярные списания за цифровые сервисы. Из `price` и `billing_cycle` сервис считает месячную стоимость, `next_charge_date` нужна для перечня ближайших списаний.

| Поле               | Тип             | Ограничения                                                   |
| ------------------ | --------------- | ------------------------------------------------------------- |
| `id`               | `UUID`          | PK, генерирует сервис                                         |
| `user_id`          | `UUID`          | NOT NULL                                                      |
| `name`             | `TEXT`          | NOT NULL, 1–100 символов; уникально для пользователя без учёта регистра |
| `price`            | `NUMERIC(12,2)` | NOT NULL, > 0                                                 |
| `billing_cycle`    | `TEXT`          | NOT NULL, одно из `weekly`, `monthly`, `quarterly`, `yearly`  |
| `next_charge_date` | `DATE`          | NOT NULL                                                      |
| `created_at`       | `TIMESTAMPTZ`   | NOT NULL, DEFAULT `now()`                                     |
| `updated_at`       | `TIMESTAMPTZ`   | NOT NULL, DEFAULT `now()`                                     |

### `debts` — задолженности

Сумма к погашению и срок. Из них сервис считает ежемесячный платёж.

| Поле         | Тип             | Ограничения               |
| ------------ | --------------- | ------------------------- |
| `id`         | `UUID`          | PK                        |
| `user_id`    | `UUID`          | NOT NULL                  |
| `creditor`   | `TEXT`          | NOT NULL, 1–100 символов  |
| `amount`     | `NUMERIC(12,2)` | NOT NULL, > 0             |
| `due_date`   | `DATE`          | NOT NULL                  |
| `created_at` | `TIMESTAMPTZ`   | NOT NULL, DEFAULT `now()` |
| `updated_at` | `TIMESTAMPTZ`   | NOT NULL, DEFAULT `now()` |

### `goals` — накопительные цели

Целевая сумма, срок и приоритет. Свободный остаток распределяется между активными целями по убыванию приоритета. `saved_amount` — сколько уже накоплено.

| Поле            | Тип             | Ограничения                                               |
| --------------- | --------------- | --------------------------------------------------------- |
| `id`            | `UUID`          | PK                                                        |
| `user_id`       | `UUID`          | NOT NULL                                                  |
| `name`          | `TEXT`          | NOT NULL, 1–100 символов                                  |
| `target_amount` | `NUMERIC(12,2)` | NOT NULL, > 0                                             |
| `saved_amount`  | `NUMERIC(12,2)` | NOT NULL, DEFAULT 0, ≥ 0; `goals_saved_within_target`: ≤ `target_amount` |
| `target_date`   | `DATE`          | NOT NULL                                                  |
| `priority`      | `INTEGER`       | NOT NULL, 1–10                                            |
| `status`        | `TEXT`          | NOT NULL, DEFAULT `active`; `active`, `completed`, `archived` |
| `created_at`    | `TIMESTAMPTZ`   | NOT NULL, DEFAULT `now()`                                 |
| `updated_at`    | `TIMESTAMPTZ`   | NOT NULL, DEFAULT `now()`                                 |

### `goal_contributions` — пополнения целей

История пополнений накопительной цели. Каждое пополнение увеличивает `goals.saved_amount` на свою сумму в той же транзакции (см. ниже).

| Поле         | Тип             | Ограничения                                         |
| ------------ | --------------- | --------------------------------------------------- |
| `id`         | `UUID`          | PK                                                  |
| `goal_id`    | `UUID`          | NOT NULL, FK → `goals.id`, ON DELETE CASCADE        |
| `amount`     | `NUMERIC(12,2)` | NOT NULL, > 0                                       |
| `note`       | `TEXT`          | NULL, до 200 символов                               |
| `created_at` | `TIMESTAMPTZ`   | NOT NULL, DEFAULT `now()`                           |

`ON DELETE CASCADE`: история пополнений не имеет смысла без цели, поэтому удаление цели удаляет и её пополнения.

### `income_sources` — источники дохода (Profile Service)

| Поле             | Тип            | Ограничения                                                              |
| ---------------- | -------------- | ------------------------------------------------------------------------ |
| `id`             | `UUID`         | PK                                                                       |
| `user_id`        | `UUID`         | NOT NULL, FK → `users.id`, ON DELETE CASCADE                             |
| `name`           | `TEXT`         | NOT NULL, 1–100 символов                                                 |
| `pay_period`     | `TEXT`         | NOT NULL; `hourly`, `daily`, `weekly`, `monthly` или `fixed`             |
| `rate`           | `NUMERIC(12,2)` | NOT NULL, > 0; ставка за час, день, неделю или месяц                    |
| `units_per_week` | `NUMERIC(5,2)` | часы (до 168) или дни (до 7) в неделю; обязателен для `hourly` и `daily`, для остальных NULL |
| `is_regular`     | `BOOLEAN`      | NOT NULL, DEFAULT `true`; нерегулярный доход не входит в гарантированный |
| `created_at`, `updated_at` | `TIMESTAMPTZ` | NOT NULL, DEFAULT `now()`                                       |

Месячный доход не хранится, а считается при чтении: для почасовой и подневной оплаты ставка × `units_per_week` × 52 / 12, для недельной — ставка × 52 / 12.

### `essential_expenses` — обязательные расходы (Profile Service)

| Поле       | Тип             | Ограничения                                          |
| ---------- | --------------- | ---------------------------------------------------- |
| `user_id`  | `UUID`          | FK → `users.id`, ON DELETE CASCADE; часть PK         |
| `category` | `TEXT`          | `rent`, `food`, `utilities` или `transport`; часть PK |
| `amount`   | `NUMERIC(12,2)` | NOT NULL, ≥ 0; сумма в месяц                         |

Составной первичный ключ `(user_id, category)` не даёт завести категорию дважды.

## Ограничения целостности

- **Первичные ключи** — `UUID` во всех таблицах, кроме `essential_expenses` с составным ключом. Идентификаторы генерирует сервис, поэтому их нельзя перебрать по порядку, как `SERIAL`.
- **Внешние ключи:** `goal_contributions.goal_id → goals.id`, `income_sources.user_id → users.id`, `essential_expenses.user_id → users.id`. Запись не может ссылаться на несуществующую цель или пользователя.
- **NOT NULL** — на всех полях, кроме необязательного комментария `goal_contributions.note` и `income_sources.units_per_week`.
- **UNIQUE** `subscriptions (user_id, lower(name))`: одна и та же подписка, заведённая дважды, удвоила бы её стоимость в месячном бюджете — ровно ту ошибку, от которой приложение защищает пользователя. Регистр не учитывается, чтобы `Netflix` и `netflix` считались одной подпиской. Нарушение возвращается клиенту как `409 Conflict`.
- **CHECK** повторяют правила API: суммы положительны, перечислимые поля принимают только допустимые значения, `saved_amount` не превышает `target_amount`. Если ошибка в коде пропустит неверное значение мимо валидации, база его не примет.

Деньги хранятся в `NUMERIC(12,2)`, а не во `float`: двоичная плавающая точка не представляет точно `0.10`, и суммы накапливали бы ошибку округления.

## Индексы

| Индекс                              | Миграция | Запрос, который он ускоряет                                       |
| ----------------------------------- | -------- | ----------------------------------------------------------------- |
| `subscriptions_user_created_idx`    | 1        | `GET /subscriptions`: `WHERE user_id = $1 ORDER BY created_at, id` |
| `debts_user_created_idx`            | 1        | `GET /debts`: то же                                               |
| `goals_user_created_idx`            | 1        | `GET /goals` без фильтра                                          |
| `goal_contributions_goal_created_idx` | 1      | `GET /goals/{id}/contributions` и каскадное удаление по `goal_id` (PostgreSQL не создаёт индекс под внешний ключ сам) |
| `subscriptions_user_name_key`       | 1        | Уникальный индекс, реализует ограничение UNIQUE                   |
| `goals_user_status_idx`             | 2        | `GET /goals?status=active`                                        |
| `income_sources_user_created_idx` (Profile Service) | profile 2 | `GET /income-sources` и сумма доходов в `GET /users/me/baseline` |
| `users_email_key` (Profile Service) | profile 1 | `POST /auth/login`: `WHERE email = $1`; заодно уникальность email |

**Обоснование `goals_user_status_idx (user_id, status, created_at, id)`.** Самый частый запрос к целям — список активных целей пользователя: экран целей открывается с фильтром `status=active`, и тот же набор нужен при распределении свободного остатка. Индекс покрывает и условие `WHERE user_id = $1 AND status = $2`, и сортировку `ORDER BY created_at, id`, поэтому PostgreSQL читает ровно одну страницу результата из индекса без отдельной сортировки. Индекс только по `user_id` заставил бы читать все цели пользователя, включая завершённые и архивные, которых со временем становится большинство.

## Миграции

| Файл                                 | Что делает                                                               |
| ------------------------------------ | ------------------------------------------------------------------------ |
| `M001_CreateBudgetSchema.swift`      | Создаёт четыре таблицы со всеми ограничениями и базовыми индексами        |
| `M002_AddGoalStatusIndex.swift`      | Добавляет индекс `goals_user_status_idx` под фильтр `GET /goals?status=` |
| `M003_NotifySummaryChanged.swift`    | Добавляет функцию `notify_summary_changed` и триггеры на `subscriptions`, `debts`, `goals` для сброса кэша сводки на других репликах |

**Триггеры `003_notify_summary_changed`.** У каждой реплики Budget Service свой кэш сводки, поэтому о записи должны узнать все. После `INSERT`, `UPDATE` и `DELETE` строки триггер вызывает `pg_notify('summary_changed', …)` с JSON из `userId` и `writer` (`application_name` записавшего процесса). PostgreSQL доставляет уведомление только при коммите: новый путь записи не может о нём забыть, а откатившаяся транзакция ничего не шлёт. Пополнения целей обновляют `goals`, поэтому отдельный триггер для них не нужен.

Profile Service ведёт свою схему миграциями Fluent (таблица истории `_fluent_migrations`):

| Файл                    | Что делает                                                          |
| ----------------------- | ------------------------------------------------------------------- |
| `CreateUsers.swift`     | `001_create_users`: таблица `users` с UNIQUE email и CHECK на роль   |
| `CreateIncomeAndExpenses.swift` | `002_create_income_and_expenses`: таблицы `income_sources` и `essential_expenses` |

```bash
# из корня репозитория, настройки .env загружены: set -a && . ./.env && set +a
DB_NAME=netly_profile .run/bin/profile migrate --yes            # применить
DB_NAME=netly_profile .run/bin/profile migrate --revert --yes   # откатить последний пакет
```

Миграции Budget Service должны оставаться совместимыми с предыдущей версией кода: откат сервиса (`stack.sh rollback budget`) их не отменяет. Неизвестные ей более новые миграции старая версия пропускает и при запуске не падает.

Инструмент — [`postgres-migrations`](https://github.com/hummingbird-project/postgres-migrations) из экосистемы Hummingbird. Применённые миграции он записывает в таблицу `_hb_pg_migrations` и выполняет их в одной транзакции: если упадёт любая, схема останется прежней.

```bash
App migrate    # применить все неприменённые миграции
App rollback   # откатить последнюю применённую миграцию
App            # запустить сервер; он не стартует, если схема отстаёт от кода
```

Собранный бинарник (`scripts/build.sh`; `scripts/stack.sh up` сам применяет миграции перед запуском сервисов):

```bash
DB_NAME=netly_budget .run/bin/budget migrate
DB_NAME=netly_budget .run/bin/budget rollback
```

## Транзакция: пополнение цели

`POST /api/v1/goals/{id}/contributions` затрагивает две таблицы:

1. `INSERT INTO goal_contributions …` — запись о пополнении;
2. `UPDATE goals SET saved_amount = saved_amount + $amount …` — новый накопленный остаток.

Оба шага выполняются в одной транзакции (`PostgresClient.withTransaction`). Если пополнение превышает цель, второй шаг нарушает `CHECK goals_saved_within_target`, и PostgreSQL откатывает транзакцию целиком: запись о пополнении из первого шага тоже исчезает. Без транзакции в истории осталось бы пополнение, которого нет в накопленной сумме.

Проверка выполняется в базе, а не чтением цели перед записью: две параллельные операции «прочитать остаток → проверить → записать» могли бы обе пройти проверку и вместе превысить цель. `UPDATE … saved_amount + $amount` с CHECK атомарен.

Демонстрация отката: [`docs/verification.md`](verification.md).
