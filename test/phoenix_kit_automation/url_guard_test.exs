defmodule PhoenixKitAutomation.UrlGuardTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAutomation.UrlGuard

  test "refuses loopback, private, link-local and metadata addresses" do
    for url <- [
          "http://127.0.0.1/x",
          "http://localhost:4000/",
          "http://10.1.2.3/",
          "http://172.20.0.1/",
          "http://192.168.1.1/",
          "http://169.254.169.254/latest/meta-data/",
          "http://100.64.0.1/",
          "http://0.0.0.0/",
          "http://[::1]/",
          "http://[fd00::1]/",
          "http://[fe80::1]/",
          "http://[::ffff:127.0.0.1]/",
          "http://[::127.0.0.1]/",
          "http://[64:ff9b::7f00:1]/",
          "http://[64:ff9b::a9fe:a9fe]/",
          "http://[2002:7f00:1::]/",
          "http://[2002:c0a8:101::1]/",
          "http://[2001:0:4136:e378:8000:63bf:3fff:fdd2]/",
          "http://127.1/",
          "http://2130706433/",
          "http://0x7f.0.0.1/",
          "http://203.0.113.1/",
          "http://[2001:db8::1]/",
          "http://[fec0::1]/"
        ] do
      assert UrlGuard.check(url) == {:error, :internal_address}, url
    end
  end

  test "allows a public address" do
    assert UrlGuard.check("https://1.1.1.1/") == :ok
    assert UrlGuard.check("https://[2606:4700:4700::1111]/") == :ok
    assert UrlGuard.check("https://[2002:101:101::1]/") == :ok
  end

  test "refuses other schemes and a missing host" do
    assert UrlGuard.check("file:///etc/passwd") == {:error, :unsupported_scheme}
    assert UrlGuard.check("ftp://1.1.1.1/") == {:error, :unsupported_scheme}
    assert UrlGuard.check("http:///x") == {:error, :no_host}
    assert UrlGuard.check(nil) == {:error, :no_host}
  end
end
