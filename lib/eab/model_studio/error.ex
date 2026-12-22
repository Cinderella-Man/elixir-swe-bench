defmodule Eab.ModelStudio.Error do
  @moduledoc "Safe diagnostic fields from DashScope and OpenAI-compatible rejections."
  alias Eab.Store
  defexception [:message, :status, :code, :request_id]

  def from_response(status, body, headers, key) do
    data = decode(body)
    error = if is_map(data["error"]), do: data["error"], else: data
    code = field(error["code"] || data["code"] || error["type"], key)
    detail = field(error["message"], key)

    request_id =
      field(data["request_id"] || error["request_id"] || request_id(headers), key)

    label = if code, do: "HTTP #{status}, #{code}", else: "HTTP #{status}"

    message =
      ["Model Studio rejected the request (#{label}).", detail, guidance(code)]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    %__MODULE__{message: message, status: status, code: code, request_id: request_id}
  end

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, data} when is_map(data) -> data
      _ -> %{}
    end
  end

  defp decode(body) when is_map(body), do: body
  defp decode(_), do: %{}

  defp request_id(headers) when is_map(headers) do
    (headers["x-request-id"] || headers["x-dashscope-request-id"]) |> List.wrap() |> List.first()
  end

  defp request_id(_), do: nil

  # Never persist raw bodies, headers or a credential split across stream chunks.
  defp field(value, key) when is_binary(value) do
    if String.valid?(value) do
      value
      |> Store.redact(key)
      |> String.replace(~r/[[:cntrl:]\s]+/u, " ")
      |> String.trim()
      |> String.slice(0, 320)
    end
  end

  defp field(_, _), do: nil

  defp guidance("AccessDenied.Unpurchased"),
    do:
      "Check Model Studio activation and account restrictions in the regional console before retrying."

  defp guidance("RISK.RISK_CONTROL_REJECTION" <> _),
    do: "Check Alibaba Cloud security notices or contact support before retrying."

  defp guidance(nil), do: "Check Operations → Model Logs in the regional Model Studio console."
  defp guidance(_), do: nil
end
