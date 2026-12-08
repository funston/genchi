defmodule Genchi.Claim do
  @moduledoc """
  What a pull request says it does, and how it says it was checked.
  ponytail: reads markdown headings only; an LLM can extract a real claim when bodies have no structure.
  """

  @doc "`{claim, proof}` from a PR body; either may be empty."
  def parse(body) do
    sections =
      (body || "")
      |> String.replace("\r", "")
      |> String.replace(~r/<!--.*?-->/s, "")
      |> String.replace(~r/^\s*(co-authored-by:.*|.*generated with \[?claude code.*)$/imu, "")
      # blockquotes are caveats and banners, not the claim
      |> String.replace(~r/^\s*>.*$/mu, "")
      |> String.split("\n")
      |> sections()

    {proofs, others} =
      sections
      |> Enum.reject(fn {_, text} -> text == "" end)
      |> Enum.split_with(fn {head, _} -> proof?(head) end)

    claim = others |> Enum.map(&elem(&1, 1)) |> List.first("") |> String.split("\n\n") |> hd()
    proof = Enum.map_join(proofs, "\n\n", &elem(&1, 1))
    {claim |> plain() |> cut(600), proof |> plain() |> cut(1000)}
  end

  # [{heading, text}], ignoring "headings" inside code fences
  defp sections(lines) do
    {sections, _fenced?} =
      Enum.reduce(lines, {[{"", []}], false}, fn line, {[{head, text} | rest] = all, fenced?} ->
        fenced? = if String.starts_with?(String.trim_leading(line), "```"), do: not fenced?, else: fenced?

        case not fenced? && Regex.run(~r/^\s*(?:#{"#"}{1,6}\s+(.+?)|\*\*([^*]{2,60})\*\*:?)\s*$/u, line) do
          [_ | captures] -> {[{captures |> List.last() |> String.trim(), []} | all], fenced?}
          _ -> {[{head, [line | text]} | rest], fenced?}
        end
      end)

    for {head, lines} <- Enum.reverse(sections),
        do: {head, lines |> Enum.reverse() |> Enum.join("\n") |> String.trim()}
  end

  defp proof?(heading) do
    heading =~ ~r/\b(tests?|tested|testing|test plan|verif\w*|validat\w*|evidence|proof|checks?|checked)\b/iu
  end

  defp plain(text), do: String.replace(text, "**", "")

  defp cut(text, max) do
    if String.length(text) <= max do
      text
    else
      String.replace(String.slice(text, 0, max), ~r/ [^ ]*$/u, "") <> " …"
    end
  end
end
