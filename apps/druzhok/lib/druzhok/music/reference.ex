defmodule Druzhok.Music.Reference do
  @moduledoc """
  A song's reference recording, prepared at each submit (`Druzhok.Music.submit/1`):
  the owner's file fetched from Telegram with the bot's token (`getFile`, at
  most 20 MB, 30 s), converted in the sandbox (`Druzhok.Music.Convert`) and
  uploaded to the gateway (`POST /v1/audio/references`, free). Every step runs
  before the paid submit, so any failure here has charged nothing.
  """

  require Logger

  alias Druzhok.Instance
  alias Druzhok.Music.Convert
  alias Druzhok.Ruoc.Audio
  alias Druzhok.Telegram.API

  @max_download 20 * 1024 * 1024
  @download_timeout_ms 30_000

  @doc """
  `{:ok, "aref_…"}`, or `{:error, why}` with why in Russian, for the owner
  («не удалось подготовить запись: <why>»).
  """
  def prepare(%Instance{} = inst, file_id) when is_binary(file_id) do
    with {:ok, bytes} <- download(inst, file_id),
         {:ok, mp3} <- convert(inst, bytes) do
      upload(inst, mp3)
    end
  rescue
    # Nothing paid has been sent yet: a crash here must never read as «возможно списано».
    e ->
      Logger.error("[music] #{inst.name}: preparing the recording crashed: #{Exception.message(e) |> String.slice(0, 200)}")
      {:error, "сбой при обработке"}
  catch
    kind, reason ->
      Logger.error("[music] #{inst.name}: preparing the recording failed: #{inspect({kind, reason}) |> String.slice(0, 200)}")
      {:error, "сбой при обработке"}
  end

  @doc "The largest file the bot may fetch from Telegram (`getFile`)."
  def max_bytes, do: @max_download

  defp download(inst, file_id) do
    case API.get_file(inst.telegram_token, file_id) do
      {:ok, %{"file_size" => size}} when is_integer(size) and size > @max_download ->
        {:error, "файл больше 20 МБ"}

      {:ok, %{"file_path" => path}} when is_binary(path) and path != "" ->
        case API.download_file(inst.telegram_token, path, @max_download, @download_timeout_ms) do
          {:ok, bytes} when byte_size(bytes) > 0 ->
            {:ok, bytes}

          {:error, :too_large} ->
            {:error, "файл больше 20 МБ"}

          other ->
            Logger.warning("[music] #{inst.name}: recording download failed: #{inspect(other) |> String.slice(0, 200)}")
            {:error, "Telegram не отдал файл"}
        end

      other ->
        Logger.warning("[music] #{inst.name}: getFile failed: #{inspect(other) |> String.slice(0, 200)}")
        if inspect(other) =~ "file is too big", do: {:error, "файл больше 20 МБ"}, else: {:error, "Telegram не отдал файл"}
    end
  end

  defp convert(inst, bytes) do
    case Convert.run(bytes) do
      {:ok, mp3} ->
        Logger.info("[music] #{inst.name}: recording converted (#{byte_size(bytes)} → #{byte_size(mp3)} bytes)")
        {:ok, mp3}

      {:error, :unreadable} ->
        {:error, "запись не удалось прочитать"}

      {:error, :timeout} ->
        {:error, "запись обрабатывалась слишком долго"}

      {:error, :busy} ->
        {:error, "обработка записей сейчас занята, попробуйте через пару минут"}

      {:error, _unavailable} ->
        {:error, "обработка записей сейчас недоступна"}
    end
  end

  defp upload(inst, mp3) do
    case Audio.upload_reference(inst.ruoc_api_key, mp3) do
      {:ok, id} ->
        {:ok, id}

      {:status, status, _headers, body} ->
        {type, message} = Audio.error_of(body)
        Logger.warning("[music] #{inst.name}: reference refused HTTP #{status} #{type} #{message}")

        cond do
          type in ["reference_format", "reference_too_large"] -> {:error, "запись не удалось прочитать"}
          status == 429 -> {:error, "слишком много записей сразу, попробуйте через пару минут"}
          true -> {:error, "сервис музыки не принял запись"}
        end

      {:error, reason} ->
        Logger.warning("[music] #{inst.name}: reference upload failed: #{inspect(reason) |> String.slice(0, 200)}")
        {:error, "сервис музыки не ответил"}
    end
  end
end
