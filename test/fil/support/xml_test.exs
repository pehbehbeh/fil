defmodule Fil.Support.XMLTest do
  alias Fil.Support.XML

  use ExUnit.Case, async: true

  @entity ~s(<?xml version="1.0"?><!DOCTYPE r [<!ENTITY e "expanded">]><Error><Code>&e;</Code></Error>)

  test "parses a UTF-8 response" do
    xml = ~s(<?xml version="1.0" encoding="UTF-8"?>\n<Error><Code>NoSuchKey</Code><Key>café</Key></Error>)

    assert {:ok, {"Error", [], [{"Code", [], ["NoSuchKey"]}, {"Key", [], ["café"]}]}} = XML.parse(xml)
  end

  test "refuses a DTD" do
    assert XML.parse(@entity) == {:error, :invalid_xml}
  end

  for {name, encoding, bom} <- [
        {"UTF-16LE", {:utf16, :little}, <<0xFF, 0xFE>>},
        {"UTF-16BE", {:utf16, :big}, <<0xFE, 0xFF>>}
      ] do
    test "refuses a DTD in #{name}" do
      body = String.replace(@entity, ~s(version="1.0"), ~s(version="1.0" encoding="UTF-16"))
      encoded = :unicode.characters_to_binary(body, :utf8, unquote(encoding))

      assert XML.parse(unquote(bom) <> encoded) == {:error, :invalid_xml}
    end
  end

  test "refuses a DTD in UTF-16 without a byte order mark" do
    body = String.replace(@entity, ~s(version="1.0"), ~s(version="1.0" encoding="UTF-16"))
    encoded = :unicode.characters_to_binary(body, :utf8, {:utf16, :little})

    assert XML.parse(encoded) == {:error, :invalid_xml}
  end
end
