defmodule Druzhok.Application do
  @moduledoc false
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    # The tenant-fs helper, kept open (Druzhok.TenantFiles).
    children =
      [
        Druzhok.Repo,
        {Registry, keys: :unique, name: Druzhok.Registry},
        # Proxy calls open per bot, for queue mode's drain (written by druzhok_web).
        Druzhok.Inflight,
        Druzhok.App.Identity,
        {Task.Supervisor, name: Druzhok.App.Tasks},
        {Registry, keys: :duplicate, name: Druzhok.App.Streams},
        {Finch, name: Druzhok.ApnsFinch, pools: %{default: [protocols: [:http2]]}},
        {DynamicSupervisor, name: Druzhok.Host.ProcessSup, strategy: :one_for_one}
      ] ++
        Druzhok.TenantFiles.Server.child_specs() ++
        [
          {Finch, name: Druzhok.Finch},
          {Finch, name: Druzhok.LocalFinch},
          # Plain reminder sends only (`Druzhok.Reminders`): above its 8 workers,
          # so a send never queues behind other Telegram calls. HTTP/1 only:
          # the not-sent cases (`Telegram.API.send_message_status/5`) are its pool's.
          # Adds of plain reminders under way, per bot (`Druzhok.Reminders`).
          Druzhok.Reminders.Pending,
          {Finch,
           name: Druzhok.Reminders.Finch,
           pools: %{default: [size: 16, count: 1, protocols: [:http1]]}},
          # Site uploads (Ruoc.Client.put_stream), each holding one for minutes.
          {Finch, name: Druzhok.UploadFinch, pools: %{default: [size: 8, count: 1]}},
          Druzhok.Fetch.Worker,
          # One document conversion at a time (POST /v2/docs/convert).
          Druzhok.Docs.Queue,
          Druzhok.Status,
          # cleohub_set_avatar's 3 a day per bot.
          Druzhok.Cleohub.AvatarLimit,
          # What each voice answer already bought, so a retry never pays twice.
          Druzhok.Speech.Jobs,
          # A song's submit after the owner's «Оплатить» (Druzhok.Music.pay/2).
          {Task.Supervisor, name: Druzhok.Music.TaskSup},
          # Plain reminders: the gate's classifier call and the poller's passes.
          {Task.Supervisor, name: Druzhok.Reminders.TaskSup},
          # A new bot's welcome, sent from the webhook without holding its 200 (Druzhok.Greeting).
          {Task.Supervisor, name: Druzhok.Greeting.TaskSup},
          # Long polls of GET /hooks/events waiting for a bot's song note (Druzhok.Music.Notes).
          {Registry, keys: :duplicate, name: Druzhok.Music.NoteWaiters},
          # The owners' last recordings, for a song «по записи» (the webhook keeps them).
          Druzhok.Music.Recordings,
          # At most 2 recording conversions at a time (Druzhok.Music.Convert).
          Druzhok.Music.Convert.Slots,
          # Space held for a bot's incoming files (POST /hooks/storage/reserve).
          Druzhok.StorageReservations,
          # Warm ruoc's model catalogue: a bot start reads it from the cache
          # without waiting (Runtime.Hermes sync_image_input_mode).
          {Task, &Druzhok.Ruoc.models/0}
        ] ++ manager_bot()

    opts = [strategy: :one_for_one, name: Druzhok.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # One getUpdates poller per token: ops/druzhok-run.sh turns this off, or its
  # one-off BEAM fights druzhok.service's ManagerBot (409 Conflict). The
  # display-name backfill also runs in druzhok.service only: a one-off VM has
  # an empty profile cache and would ask Telegram for every bot again.
  defp manager_bot do
    if Application.get_env(:druzhok, :manager_bot, true) do
      # Songs (Druzhok.Music): one poller, or a one-off BEAM would deliver twice.
      [Druzhok.ManagerBot, check_scripts(), sweep_docs_jobs(), sweep_audio_jobs()] ++ music_poller() ++ reminders_poller() ++ greeting_poller() ++ backfill() ++ app_watcher()
    else
      []
    end
  end

  defp app_watcher do
    if Application.get_env(:druzhok, :app_watcher, true), do: [Druzhok.App.Watcher], else: []
  end

  defp music_poller do
    if Application.get_env(:druzhok, :music_poller, true), do: [Druzhok.Music.Poller], else: []
  end

  # A new bot's welcome (Druzhok.Greeting): one poller, or a one-off BEAM could send it twice.
  defp greeting_poller do
    if Application.get_env(:druzhok, :greeting_poller, true), do: [Druzhok.Greeting.Poller], else: []
  end

  # Plain reminders (Druzhok.Reminders): one sender, or a one-off BEAM would send twice.
  defp reminders_poller do
    if Application.get_env(:druzhok, :reminders_poller, true), do: [Druzhok.Reminders.Poller], else: []
  end

  # Job dirs a crash left (Druzhok.Docs). Only in druzhok.service: a one-off
  # BEAM would delete the dir of a job the service is converting.
  defp sweep_docs_jobs do
    Supervisor.child_spec({Task, &Druzhok.Docs.sweep/0}, id: :docs_sweep)
  end

  # The same for a song's recording conversions (Druzhok.Music.Convert).
  defp sweep_audio_jobs do
    Supervisor.child_spec({Task, &Druzhok.Music.Convert.sweep/0}, id: :audio_sweep)
  end

  # A stale save script or tenant-fs helper on the box is said loudly at boot.
  defp check_scripts do
    Supervisor.child_spec({Task, &check_installed_scripts/0}, id: :script_check)
  end

  defp check_installed_scripts do
    Druzhok.Panel.Editor.check_script()
    Druzhok.TenantFiles.check_script()
  end

  defp backfill do
    if Application.get_env(:druzhok, :display_name_backfill, true),
      do: [
        Supervisor.child_spec({Task, &Druzhok.Panel.backfill_display_names/0},
          id: :display_name_backfill
        )
      ],
      else: []
  end
end
