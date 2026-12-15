defmodule ClientUtils.JourneyStageTest do
  use ExUnit.Case, async: true

  alias ClientUtils.JourneyStage

  @rows """
  <ul>
    <li><span>priya@brightwater.test</span><button value="1"></button></li>
    <li>Wants the logo by March, hates green<button value="2"></button></li>
    <li><p><b>Dana&#39;s Caf\u00e9 &amp; Co, \u6771\u4eac\u90fd\u6e0b\u8c37\u533a</b></p><button value="3"></button></li>
  </ul>
  """

  describe "in_row/4" do
    test "finds the one row showing the text, however long and however deep" do
      assert buttons("priya@brightwater.test") == ["1"]
      assert buttons("Wants the logo by March, hates green") == ["2"]
      assert buttons("Dana's Caf\u00e9 & Co, \u6771\u4eac\u90fd\u6e0b\u8c37\u533a") == ["3"]
      assert buttons("priya@kestrelbikes.test") == []
    end

    test "asks a browser in the browser's own words" do
      assert within(struct!(PhoenixTest.Playwright), "Order tiles") ==
               ~s|li:has-text("Order tiles")|
    end
  end

  defp buttons(text) do
    selector = within(%PhoenixTest.Static{}, text) <> " button"
    @rows |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.attribute("value")
  end

  defp within(session, text) do
    JourneyStage.in_row(session, "li", text, fn session ->
      send(self(), {:within, session.within})
      session
    end)

    assert_received {:within, within}
    within
  end
end
