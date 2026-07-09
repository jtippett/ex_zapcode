defmodule ExZapcode.FetchTest do
  use ExUnit.Case, async: true

  alias ExZapcode.Fetch

  defp stub(name, fun) do
    Req.Test.stub(name, fun)
    [req_options: [plug: {Req.Test, name}]]
  end

  describe "handler/1 configuration" do
    test "raises when :allow is missing" do
      assert_raise ArgumentError, ~r/:allow/, fn -> Fetch.handler([]) end
    end

    test "raises on an invalid :allow pattern" do
      assert_raise ArgumentError, fn -> Fetch.handler(allow: [123]) end
    end
  end

  describe "requests" do
    test "GET via options object returns status, ok, headers, and decoded JSON body" do
      opts = stub(:get_json, fn conn -> Req.Test.json(conn, %{"zen" => "speak"}) end)

      handler = Fetch.handler([allow: ["api.example.com"]] ++ opts)

      assert {:ok, resp} = handler.([%{"url" => "https://api.example.com/zen"}])
      assert resp["status"] == 200
      assert resp["ok"] == true
      assert resp["body"] == %{"zen" => "speak"}
      assert resp["headers"]["content-type"] =~ "application/json"
    end

    test "web-fetch style string URL argument works" do
      opts = stub(:get_str, fn conn -> Plug.Conn.send_resp(conn, 200, "pong") end)
      handler = Fetch.handler([allow: ["api.example.com"]] ++ opts)

      assert {:ok, resp} = handler.(["https://api.example.com/ping"])
      assert resp["status"] == 200
      assert resp["body"] == "pong"
    end

    test "POST with a map body sends JSON" do
      opts =
        stub(:post_json, fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert conn.method == "POST"
          assert Jason.decode!(body) == %{"q" => "hi"}
          Req.Test.json(conn, %{"echo" => true})
        end)

      handler = Fetch.handler([allow: ["api.example.com"]] ++ opts)

      assert {:ok, resp} =
               handler.([
                 %{
                   "url" => "https://api.example.com/search",
                   "method" => "POST",
                   "body" => %{"q" => "hi"}
                 }
               ])

      assert resp["ok"] == true
      assert resp["body"] == %{"echo" => true}
    end

    test "non-2xx status has ok: false but still returns the response" do
      opts = stub(:not_found, fn conn -> Plug.Conn.send_resp(conn, 404, "nope") end)
      handler = Fetch.handler([allow: ["api.example.com"]] ++ opts)

      assert {:ok, resp} = handler.([%{"url" => "https://api.example.com/x"}])
      assert resp["status"] == 404
      assert resp["ok"] == false
      assert resp["body"] == "nope"
    end
  end

  describe "policy" do
    test "a host not on the allowlist is refused without a request" do
      handler = Fetch.handler(allow: ["api.example.com"])

      assert {:ok, resp} = handler.([%{"url" => "https://evil.example.net/x"}])
      assert resp["ok"] == false
      assert resp["status"] == 0
      assert resp["error"] =~ "not allowed"
    end

    test "wildcard patterns match subdomains but not the apex" do
      handler = Fetch.handler(allow: ["*.example.com"])

      assert {:ok, %{"error" => e}} = handler.([%{"url" => "https://example.com/x"}])
      assert e =~ "not allowed"

      opts = stub(:wild, fn conn -> Plug.Conn.send_resp(conn, 200, "ok") end)
      handler = Fetch.handler([allow: ["*.example.com"]] ++ opts)
      assert {:ok, %{"status" => 200}} = handler.([%{"url" => "https://api.example.com/x"}])
    end

    test "http is refused unless allow_http: true" do
      handler = Fetch.handler(allow: ["api.example.com"])

      assert {:ok, %{"ok" => false, "error" => e}} =
               handler.([%{"url" => "http://api.example.com/x"}])

      assert e =~ "https"

      opts = stub(:plain_http, fn conn -> Plug.Conn.send_resp(conn, 200, "ok") end)
      handler = Fetch.handler([allow: ["api.example.com"], allow_http: true] ++ opts)
      assert {:ok, %{"status" => 200}} = handler.([%{"url" => "http://api.example.com/x"}])
    end

    test "allow: :any refuses loopback, private, and link-local addresses" do
      handler = Fetch.handler(allow: :any)

      for url <- [
            "https://127.0.0.1/x",
            "https://localhost/x",
            "https://10.0.0.8/x",
            "https://192.168.1.1/x",
            "https://169.254.169.254/latest/meta-data",
            "https://[::1]/x"
          ] do
        assert {:ok, %{"ok" => false, "error" => e}} = handler.([%{"url" => url}]), url
        assert e =~ "not allowed", url
      end
    end

    test "an explicitly allowlisted loopback host is permitted" do
      opts = stub(:loop, fn conn -> Plug.Conn.send_resp(conn, 200, "local") end)
      handler = Fetch.handler([allow: ["localhost"]] ++ opts)

      assert {:ok, %{"status" => 200}} = handler.([%{"url" => "https://localhost/x"}])
    end

    test "methods outside the default set are refused" do
      handler = Fetch.handler(allow: ["api.example.com"])

      assert {:ok, %{"ok" => false, "error" => e}} =
               handler.([%{"url" => "https://api.example.com/x", "method" => "DELETE"}])

      assert e =~ "method"

      opts = stub(:del, fn conn -> Plug.Conn.send_resp(conn, 204, "") end)

      handler =
        Fetch.handler([allow: ["api.example.com"], methods: ["DELETE"]] ++ opts)

      assert {:ok, %{"status" => 204}} =
               handler.([%{"url" => "https://api.example.com/x", "method" => "DELETE"}])
    end
  end

  describe "redirects" do
    test "redirects are followed and each hop is revalidated against the allowlist" do
      opts =
        stub(:redir, fn conn ->
          case conn.host do
            "a.example.com" ->
              conn
              |> Plug.Conn.put_resp_header("location", "https://b.example.com/land")
              |> Plug.Conn.send_resp(302, "")

            "b.example.com" ->
              Plug.Conn.send_resp(conn, 200, "landed")
          end
        end)

      handler = Fetch.handler([allow: ["a.example.com", "b.example.com"]] ++ opts)

      assert {:ok, %{"status" => 200, "body" => "landed"}} =
               handler.([%{"url" => "https://a.example.com/go"}])

      handler = Fetch.handler([allow: ["a.example.com"]] ++ opts)

      assert {:ok, %{"ok" => false, "error" => e}} =
               handler.([%{"url" => "https://a.example.com/go"}])

      assert e =~ "not allowed"
    end

    test "redirect loops stop at :max_redirects" do
      opts =
        stub(:loop_redir, fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "https://a.example.com/again")
          |> Plug.Conn.send_resp(302, "")
        end)

      handler = Fetch.handler([allow: ["a.example.com"], max_redirects: 3] ++ opts)

      assert {:ok, %{"ok" => false, "error" => e}} =
               handler.([%{"url" => "https://a.example.com/go"}])

      assert e =~ "redirect"
    end
  end

  describe "response safety" do
    test "bodies over :max_body_bytes are refused" do
      big = String.duplicate("x", 64 * 1024)
      opts = stub(:big, fn conn -> Plug.Conn.send_resp(conn, 200, big) end)

      handler = Fetch.handler([allow: ["api.example.com"], max_body_bytes: 1024] ++ opts)

      assert {:ok, %{"ok" => false, "error" => e}} =
               handler.([%{"url" => "https://api.example.com/big"}])

      assert e =~ "body"
    end

    test "a non-UTF8 body is base64-encoded and flagged" do
      opts =
        stub(:bin, fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/octet-stream")
          |> Plug.Conn.send_resp(200, <<0xFF, 0xFE, 0x01>>)
        end)

      handler = Fetch.handler([allow: ["api.example.com"]] ++ opts)
      assert {:ok, resp} = handler.([%{"url" => "https://api.example.com/bin"}])
      assert resp["bodyEncoding"] == "base64"
      assert Base.decode64!(resp["body"]) == <<0xFF, 0xFE, 0x01>>
    end

    test "transport errors return an error-shaped response instead of aborting" do
      opts = [req_options: [plug: fn _conn -> raise "boom" end, retry: false]]
      handler = Fetch.handler([allow: ["api.example.com"]] ++ opts)

      assert {:ok, %{"ok" => false, "status" => 0, "error" => e}} =
               handler.([%{"url" => "https://api.example.com/x"}])

      assert e != ""
    end
  end

  describe "end-to-end through the VM" do
    test "guest code awaits fetch and reads the decoded body" do
      opts = stub(:e2e, fn conn -> Req.Test.json(conn, %{"temp" => 18}) end)

      assert {:ok, 18, ""} =
               ExZapcode.Sandbox.run(
                 ~s[const r = await fetch({ url: "https://api.example.com/weather" }); r.body.temp],
                 functions: %{"fetch" => Fetch.handler([allow: ["api.example.com"]] ++ opts)}
               )
    end

    test "guest code can branch on a policy refusal" do
      assert {:ok, "blocked", ""} =
               ExZapcode.Sandbox.run(
                 ~s[const r = await fetch({ url: "https://evil.example.net/x" }); r.ok ? "fetched" : "blocked"],
                 functions: %{"fetch" => Fetch.handler(allow: ["api.example.com"])}
               )
    end
  end
end
