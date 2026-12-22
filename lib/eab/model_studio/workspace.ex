defmodule Eab.ModelStudio.Workspace do
  @moduledoc "Validated Model Studio destinations. A workspace host never selects a budget."
  alias Eab.Store

  @path "model-studio/default-workspace.json"
  @singapore "https://dashscope-intl.aliyuncs.com"
  @suffix ".eu-central-1.maas.aliyuncs.com"
  @api "/compatible-mode/v1"
  @deployments [
    {"international", "Singapore · International"},
    {"global", "Frankfurt · Global"},
    {"european-union", "Frankfurt · European Union"}
  ]

  def deployments, do: @deployments
  def label(site), do: elem(List.keyfind(@deployments, site, 0), 1)
  def region("international"), do: "ap-southeast-1"
  def region(site) when site in ["global", "european-union"], do: "eu-central-1"

  # Remember only a non-secret host and scope. No credential persistence.
  def configure!(site, host) do
    workspace = new!(site, host)
    Store.write(@path, %{"site" => site, "host" => workspace.host})
  end

  def default do
    case Store.read(@path) do
      nil -> new!("international", "")
      %{"site" => site, "host" => host} -> new!(site, host)
    end
  rescue
    _ -> nil
  end

  def new!("international", "") do
    %{site: "international", host: "", origin: @singapore, url: @singapore <> @api}
  end

  def new!(site, host) when site in ["global", "european-union"] and is_binary(host) do
    # The console issues ws-... IDs and the API docs also show llm-... IDs.
    # Rebuild the HTTPS origin from the ID. Never forward a key to an arbitrary URL.
    case Regex.run(
           ~r/\A(?:https:\/\/)?((?:ws|llm)-[a-z0-9][a-z0-9-]{0,57}[a-z0-9])(?:\.eu-central-1\.maas\.aliyuncs\.com(?:\/compatible-mode\/v1|\/api\/v1)?\/?)?\z/,
           String.trim(host)
         ) do
      [_, id] ->
        host = id <> @suffix
        origin = "https://" <> host
        %{site: site, host: host, origin: origin, url: origin <> @api}

      _ ->
        raise ArgumentError, "Enter the Frankfurt API Host or workspace ID from Workspaces"
    end
  end

  def new!(_, _), do: raise(ArgumentError, "Invalid Model Studio workspace or deployment")

  def from_endpoint!(%{"backend" => "model_studio", "profile" => profile, "url" => url}) do
    workspace =
      case profile do
        %{"region" => "ap-southeast-1"} when not is_map_key(profile, "service_site") ->
          new!("international", "")

        %{"region" => "eu-central-1", "service_site" => site}
        when site in ["global", "european-union"] ->
          new!(site, url)

        _ ->
          raise "Invalid Model Studio deployment"
      end

    unless url == workspace.url,
      do: raise("Model Studio URL does not match the selected Frankfurt or Singapore endpoint")

    workspace
  end

  def from_endpoint!(_), do: raise("Invalid Model Studio endpoint")
end
