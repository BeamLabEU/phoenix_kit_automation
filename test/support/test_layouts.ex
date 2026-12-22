defmodule PhoenixKitAutomation.Test.Layouts do
  @moduledoc false
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en"><head><title>Test</title></head><body>{@inner_content}</body></html>
    """
  end

  def app(assigns) do
    ~H"""
    <div :if={msg = Phoenix.Flash.get(@flash, :info)} id="flash-info">{msg}</div>
    <div :if={msg = Phoenix.Flash.get(@flash, :error)} id="flash-error">{msg}</div>
    {@inner_content}
    """
  end
end
