defmodule ExZapcode.Fetch do
  @moduledoc """
  A batteries-included, SSRF-safe `fetch` tool for sandboxed guest code.

  Builds a handler for the `ExZapcode.Sandbox` `:functions` map that lets guest
  TypeScript make HTTP requests through [Req](https://hex.pm/packages/req) —
  with the safety rails you want when the code being run was written by an AI
  agent:

    * **Host allowlist, required.** Requests go only to hosts you name
      (`"api.example.com"`, or `"*.example.com"` for subdomains). `allow: :any`
      opts out, but still refuses loopback, private-range, and link-local
      addresses.
    * **HTTPS only** unless `allow_http: true`.
    * **Redirects are re-validated** hop by hop against the same policy.
    * **Response bodies are capped** (`:max_body_bytes`, default 5 MiB).
    * **Method allowlist** (default `GET`/`HEAD`/`POST`).

  Policy refusals and transport errors come back to the guest as an ordinary
  response object with `ok: false` and an `error` string — the agent can read
  the reason and adapt, rather than the whole run aborting.

  ## Usage

      {:ok, temp, _out} =
        ExZapcode.Sandbox.run(
          \"\"\"
          const r = await fetch({ url: "https://api.example.com/weather?city=London" });
          r.ok ? r.body.temp : null
          \"\"\",
          functions: %{"fetch" => ExZapcode.Fetch.handler(allow: ["api.example.com"])}
        )

  From the guest's side:

      // options object (TS tool convention)…
      const r = await fetch({ url, method: "POST", headers: {...}, body: {...} });
      // …or web-fetch style
      const r2 = await fetch("https://api.example.com/zen");

      r.status        // 200
      r.ok            // true when status is 2xx
      r.headers       // { "content-type": "application/json", ... }
      r.body          // JSON responses arrive decoded; others as a string
      r.bodyEncoding  // "base64" when the body was not valid UTF-8
      r.error         // present when ok is false and no response was made

  A map `body` in the request is JSON-encoded with a `content-type:
  application/json` header; a string `body` is sent as-is.

  Requires the optional dependency `{:req, "~> 0.5"}`.

  ## Options

    * `:allow` (required) — list of host patterns, or `:any`
    * `:allow_http` — permit plain `http://` URLs (default `false`)
    * `:methods` — allowed HTTP methods (default `["GET", "HEAD", "POST"]`)
    * `:max_redirects` — redirect hops to follow (default `5`)
    * `:max_body_bytes` — response body cap (default `5_242_880`)
    * `:timeout` — receive timeout in milliseconds (default `10_000`)
    * `:req_options` — extra options merged into the `Req` request (retries,
      test plugs, …)

  > #### DNS is not pinned {: .warning}
  > The allowlist matches URL hostnames. It does not resolve them, so it cannot
  > defend against a hostname you allowlisted later resolving to a private
  > address (DNS rebinding). Only allowlist hosts you trust.
  """

  @compile {:no_warn_undefined, [Req, Req.Response, Jason]}

  @default_methods ["GET", "HEAD", "POST"]

  @defaults %{
    allow_http: false,
    methods: @default_methods,
    max_redirects: 5,
    max_body_bytes: 5 * 1024 * 1024,
    timeout: 10_000,
    req_options: []
  }

  @doc """
  Builds a `fetch` handler for the `ExZapcode.Sandbox` `:functions` map.

  Validates options eagerly and raises `ArgumentError` on a missing or invalid
  `:allow`, or when `Req` is not available. See the module documentation for
  the option list and guest-facing behavior.
  """
  @spec handler(keyword()) :: (list() -> ExZapcode.Sandbox.handler_result())
  def handler(opts) when is_list(opts) do
    unless Code.ensure_loaded?(Req) do
      raise ArgumentError,
            "ExZapcode.Fetch requires the optional dependency :req — " <>
              ~s(add `{:req, "~> 0.5"}` to your deps)
    end

    allow = validate_allow!(opts)

    config =
      @defaults
      |> Map.merge(Map.new(Keyword.take(opts, Map.keys(@defaults))))
      |> Map.put(:allow, allow)
      |> Map.update!(:methods, fn methods -> Enum.map(methods, &String.upcase/1) end)

    fn args -> {:ok, fetch(args, config)} end
  end

  # ── request entry ───────────────────────────────────────────────────────────

  defp fetch([url], config) when is_binary(url), do: fetch([%{"url" => url}], config)

  defp fetch([url, request], config) when is_binary(url) and is_map(request),
    do: fetch([Map.put(request, "url", url)], config)

  defp fetch([%{"url" => url} = request], config) when is_binary(url) do
    method = request |> Map.get("method", "GET") |> String.upcase()

    cond do
      method not in config.methods ->
        refuse("method #{method} is not allowed (allowed: #{Enum.join(config.methods, ", ")})")

      true ->
        case check_url(url, config) do
          :ok -> request_with_redirects(url, method, request, config, config.max_redirects)
          {:error, reason} -> refuse(reason)
        end
    end
  end

  defp fetch(_args, _config) do
    refuse("fetch expects a URL string or an options object with a \"url\" key")
  end

  # ── policy ──────────────────────────────────────────────────────────────────

  defp validate_allow!(opts) do
    case Keyword.fetch(opts, :allow) do
      {:ok, :any} ->
        :any

      {:ok, patterns} when is_list(patterns) and patterns != [] ->
        Enum.each(patterns, fn p ->
          unless is_binary(p) do
            raise ArgumentError, "invalid :allow pattern: #{inspect(p)} (expected a string)"
          end
        end)

        Enum.map(patterns, &String.downcase/1)

      _ ->
        raise ArgumentError,
              "ExZapcode.Fetch.handler/1 requires :allow — a list of host patterns " <>
                ~s{(e.g. allow: ["api.example.com", "*.example.org"]) or :any}
    end
  end

  defp check_url(url, config) do
    uri = URI.parse(url)

    cond do
      uri.scheme not in allowed_schemes(config) ->
        {:error, scheme_error(uri.scheme, config)}

      uri.host in [nil, ""] ->
        {:error, "url has no host: #{url}"}

      not host_allowed?(String.downcase(uri.host), config.allow) ->
        {:error, "host #{uri.host} is not allowed"}

      true ->
        :ok
    end
  end

  defp allowed_schemes(%{allow_http: true}), do: ["https", "http"]
  defp allowed_schemes(_config), do: ["https"]

  defp scheme_error(scheme, %{allow_http: false}) when scheme in ["http"],
    do: "http urls are refused; use https or set allow_http: true"

  defp scheme_error(scheme, _config), do: "unsupported url scheme: #{inspect(scheme)}"

  defp host_allowed?(host, :any), do: not private_host?(host)

  defp host_allowed?(host, patterns) do
    Enum.any?(patterns, fn
      "*." <> apex -> String.ends_with?(host, "." <> apex)
      pattern -> host == pattern
    end)
  end

  defp private_host?("localhost"), do: true

  defp private_host?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, addr} -> private_address?(addr)
      {:error, _} -> false
    end
  end

  defp private_address?({127, _, _, _}), do: true
  defp private_address?({10, _, _, _}), do: true
  defp private_address?({172, b, _, _}) when b in 16..31, do: true
  defp private_address?({192, 168, _, _}), do: true
  defp private_address?({169, 254, _, _}), do: true
  defp private_address?({0, _, _, _}), do: true
  # ::1 loopback and :: unspecified
  defp private_address?({0, 0, 0, 0, 0, 0, 0, last}) when last in 0..1, do: true
  # IPv4-mapped ::ffff:a.b.c.d
  defp private_address?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: private_address?({div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)})

  # fe80::/10 link-local, fc00::/7 unique-local
  defp private_address?({first, _, _, _, _, _, _, _})
       when (first >= 0xFE80 and first <= 0xFEBF) or (first >= 0xFC00 and first <= 0xFDFF),
       do: true

  defp private_address?(_addr), do: false

  # ── request execution ───────────────────────────────────────────────────────

  defp request_with_redirects(_url, _method, _request, _config, hops_left) when hops_left < 0 do
    refuse("too many redirects")
  end

  defp request_with_redirects(url, method, request, config, hops_left) do
    case perform(url, method, request, config) do
      {:ok, %{status: status} = resp} when status in [301, 302, 303, 307, 308] ->
        case redirect_location(resp, url) do
          nil ->
            encode_response(resp, config)

          location ->
            case check_url(location, config) do
              :ok ->
                {method, request} = redirect_method(status, method, request)
                request_with_redirects(location, method, request, config, hops_left - 1)

              {:error, reason} ->
                refuse("redirect to #{location} refused: #{reason}")
            end
        end

      {:ok, resp} ->
        encode_response(resp, config)

      {:error, reason} ->
        refuse(reason)
    end
  end

  defp perform(url, method, request, config) do
    {body_opts, headers} =
      encode_request_body(Map.get(request, "body"), Map.get(request, "headers", %{}))

    req =
      [
        url: url,
        method: method_atom(method),
        headers: headers,
        # The policy loop above follows redirects itself; body decoding happens
        # in encode_response/2 so the size cap sees raw bytes.
        redirect: false,
        decode_body: false,
        retry: false,
        receive_timeout: config.timeout
      ]
      |> Keyword.merge(body_opts)
      |> Keyword.merge(query_opts(request))
      |> Keyword.merge(config.req_options)
      |> Req.new()

    case Req.request(req) do
      {:ok, resp} -> {:ok, resp}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp method_atom(method), do: method |> String.downcase() |> String.to_existing_atom()

  defp query_opts(%{"query" => query}) when is_map(query), do: [params: Map.to_list(query)]
  defp query_opts(_request), do: []

  defp encode_request_body(nil, headers), do: {[], headers}
  defp encode_request_body(body, headers) when is_binary(body), do: {[body: body], headers}
  defp encode_request_body(body, headers), do: {[json: body], headers}

  defp redirect_location(resp, current_url) do
    case Req.Response.get_header(resp, "location") do
      [location | _] -> current_url |> URI.merge(location) |> URI.to_string()
      [] -> nil
    end
  end

  # 303 always becomes GET; 301/302 conventionally demote POST to GET;
  # 307/308 preserve method and body.
  defp redirect_method(303, _method, request), do: {"GET", Map.drop(request, ["body"])}

  defp redirect_method(status, "POST", request) when status in [301, 302],
    do: {"GET", Map.drop(request, ["body"])}

  defp redirect_method(_status, method, request), do: {method, request}

  # ── response encoding ───────────────────────────────────────────────────────

  defp encode_response(resp, config) do
    body = resp.body || ""

    if is_binary(body) and byte_size(body) > config.max_body_bytes do
      refuse("response body exceeds max_body_bytes (#{config.max_body_bytes})")
    else
      headers = encode_headers(resp)

      %{
        "status" => resp.status,
        "ok" => resp.status in 200..299,
        "headers" => headers
      }
      |> Map.merge(encode_body(body, Map.get(headers, "content-type", "")))
    end
  end

  defp encode_headers(resp) do
    Map.new(resp.headers, fn {name, values} -> {name, Enum.join(List.wrap(values), ", ")} end)
  end

  defp encode_body(body, content_type) when is_binary(body) do
    cond do
      not String.valid?(body) ->
        %{"body" => Base.encode64(body), "bodyEncoding" => "base64"}

      content_type =~ "json" and body != "" ->
        case Jason.decode(body) do
          {:ok, decoded} -> %{"body" => decoded}
          {:error, _} -> %{"body" => body}
        end

      true ->
        %{"body" => body}
    end
  end

  defp encode_body(body, _content_type), do: %{"body" => body}

  defp refuse(reason) do
    %{"status" => 0, "ok" => false, "error" => reason, "headers" => %{}, "body" => ""}
  end
end
