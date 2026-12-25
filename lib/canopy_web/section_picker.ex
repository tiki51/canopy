defmodule CanopyWeb.SectionPicker do
  @moduledoc """
  The section pickers on the New channel form and the playbook Start page:
  "No section" (`""`), a section's name, or "New section…", whose value is
  `new/0`. Section names are trimmed when saved, so a value with a leading
  space can never be one. An option reads `label/1` (the icon, then the
  name); its value is the name.
  """

  @new " new"

  @doc "The option value of \"New section…\"."
  def new, do: @new

  @doc """
  A section's option text: its icon before the name ("🚀 Releases"), or the
  name alone. The option's value stays the bare name.
  """
  def label(%{icon: icon, name: name}) when is_binary(icon) and icon != "", do: "#{icon} #{name}"
  def label(%{name: name}), do: name
end
