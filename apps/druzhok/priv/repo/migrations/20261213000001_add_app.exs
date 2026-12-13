defmodule Druzhok.Repo.Migrations.AddApp do
  use Ecto.Migration

  def change do
    alter table(:instances) do
      add(:app_account_id, :string)
      add(:app_main_session, :string)
      add(:api_server_key, :string)
      add(:ruoc_partner, :string, null: false, default: "main")
    end

    create(unique_index(:instances, [:app_account_id]))

    # Unix seconds throughout the app tables.
    for name <- [:app_sessions, :app_cleanup] do
      create table(name) do
        add(:instance_id, references(:instances, on_delete: :delete_all), null: false)
        add(:session_id, :string, null: false)
        add(:created_at, :integer, null: false)
      end

      create(unique_index(name, [:instance_id, :session_id]))
    end

    alter(table(:app_sessions), do: add(:title, :string))

    create table(:app_runs) do
      add(:instance_id, references(:instances, on_delete: :delete_all), null: false)
      add(:session_id, :string, null: false)
      add(:run_id, :string, null: false)
      add(:state, :string, null: false)
      add(:started_at, :integer, null: false)
    end

    create(unique_index(:app_runs, [:instance_id, :run_id]))
    create(index(:app_runs, [:state, :started_at]))

    create table(:app_link_codes) do
      add(:instance_id, references(:instances, on_delete: :delete_all), null: false)
      add(:code_hash, :binary, null: false)
      add(:expires_at, :integer, null: false)
      add(:used_at, :integer)
    end

    create(unique_index(:app_link_codes, [:instance_id]))
    create(unique_index(:app_link_codes, [:code_hash]))

    create table(:app_push_tokens) do
      add(:instance_id, references(:instances, on_delete: :delete_all), null: false)
      add(:token, :string, null: false)
      add(:env, :string, null: false)
      add(:updated_at, :integer, null: false)
    end

    create(unique_index(:app_push_tokens, [:token]))

    create table(:app_paused_jobs) do
      add(:instance_id, references(:instances, on_delete: :delete_all), null: false)
      add(:job_id, :string, null: false)
    end

    create(unique_index(:app_paused_jobs, [:instance_id, :job_id]))
  end
end
