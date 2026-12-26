# Contributing

Bug reports, fixes and small features are welcome. For anything larger, open
an issue first so we can agree on the shape before you write it.

## Running the tests

The tests run against a real Postgres. Start one on port 5441:

```
docker run -d --name ecto_partition_pg -e POSTGRES_PASSWORD=postgres -p 5441:5432 postgres:17
mix deps.get
mix test
```

Or point `DATABASE_URL` at any Postgres you can create tables in.

## Before opening a pull request

```
mix format
mix credo --strict
mix dialyzer
mix test
```

CI runs the same checks on the oldest and newest supported Elixir and
Postgres versions.

- Add a test for every bug fix that fails without the fix.
- Keep docs and comments short and plain.
- Add a line to `CHANGELOG.md` under an "Unreleased" heading.
