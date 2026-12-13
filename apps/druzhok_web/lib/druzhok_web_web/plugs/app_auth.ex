defmodule DruzhokWebWeb.Plugs.AppAuth do
  import Plug.Conn
  alias Druzhok.App.{Accounts, Identity}
  alias DruzhokWebWeb.{Panel.Limiter, Plugs.PanelAuth}

  def init(opts), do: opts

  def call(conn, _) do
    with ["Bearer ruoc_" <> _ = bearer] <- get_req_header(conn, "authorization"),
         "Bearer " <> key = bearer,
         true <- Limiter.allow?({:app, Identity.hash(key)}, 120),
         {:ok, account} <- Identity.lookup(key) do
      bot = Accounts.bot(account)
      if bot, do: Identity.touch(bot.id)

      conn
      |> put_resp_header("cache-control", "no-store")
      |> assign(:auth_date, System.system_time(:second))
      |> assign(:account_id, account)
      |> assign(:instance, bot)
    else
      false -> error(conn, :too_many_attempts)
      {:error, type} -> error(conn, type)
      _ -> error(conn, :invalid_key)
    end
  end

  @errors %{
    invalid_key: {401, "Войдите снова"},
    email_unconfirmed: {403, "Подтвердите почту"},
    no_bot: {404, "У вас пока нет Клео"},
    not_found: {404, "Не найдено"},
    bot_exists: {409, "У вас уже есть Клео"},
    bot_linked: {409, "Эта Клео уже привязана"},
    no_slots: {503, "Пока нет свободных мест"},
    creation_closed: {503, "Создание временно закрыто"},
    waking: {503, "Клео просыпается…"},
    bad_code: {400, "Код неверный или устарел"},
    too_many_attempts: {429, "Слишком много попыток. Попробуйте позже"},
    unavailable: {503, "Сервис временно недоступен"},
    invalid_request: {400, "Проверьте запрос"},
    main_chat: {409, "Главный чат нельзя удалить"}
  }
  def error(conn, type) do
    {status, message} = Map.fetch!(@errors, type)
    conn = if type == :waking, do: put_resp_header(conn, "retry-after", "5"), else: conn
    PanelAuth.error(conn, status, Atom.to_string(type), message)
  end
end
