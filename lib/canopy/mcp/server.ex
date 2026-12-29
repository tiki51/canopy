defmodule Canopy.MCP.Server do
  @moduledoc """
  The Canopy MCP server. One component per tool; identity for every call comes
  from the plugin-stamped `canopy_session_id` (see `Canopy.MCP.Identity`).

  Started from the application supervisor as
  `{Canopy.MCP.Server, transport: :streamable_http}` and reached through the
  `/mcp` scope in `CanopyWeb.Router`.
  """

  use Anubis.Server,
    name: "Canopy",
    version: Mix.Project.config()[:version],
    capabilities: [:tools]

  alias Canopy.MCP.Tools

  component(Tools.ChannelsList, name: "channels_list")
  component(Tools.Permission, name: "permission")
  component(Tools.ChannelGet, name: "channel_get")
  component(Tools.MessagesRead, name: "messages_read")
  component(Tools.MessageGet, name: "message_get")
  component(Tools.MessagesSearch, name: "messages_search")
  component(Tools.MessageSend, name: "message_send")
  component(Tools.ThreadReply, name: "thread_reply")
  component(Tools.React, name: "react")
  component(Tools.TaskGet, name: "task_get")
  component(Tools.TaskUpdate, name: "task_update")
  component(Tools.AgentsList, name: "agents_list")
  component(Tools.DelegateTask, name: "delegate_task")
  component(Tools.HandoffTask, name: "handoff_task")
  component(Tools.HandoffGet, name: "handoff_get")
  component(Tools.HandoffAccept, name: "handoff_accept")
  component(Tools.HandoffReject, name: "handoff_reject")
  component(Tools.DmStart, name: "dm_start")
  component(Tools.DmSwitchRepository, name: "dm_switch_repository")
  component(Tools.Pass, name: "pass")
  component(Tools.Escalate, name: "escalate")
  component(Tools.ChannelCreate, name: "channel_create")
  component(Tools.ChannelAddMembers, name: "channel_add_members")
  component(Tools.ChannelRemoveMembers, name: "channel_remove_members")
  component(Tools.ChannelBriefSet, name: "channel_brief_set")
  component(Tools.ScheduleCreate, name: "schedule_create")
  component(Tools.SchedulesList, name: "schedules_list")
  component(Tools.ScheduleCancel, name: "schedule_cancel")
  component(Tools.MemorySearch, name: "memory_search")
  component(Tools.MemoryGet, name: "memory_get")
  component(Tools.MemoryNoteWrite, name: "memory_note_write")
  component(Tools.MemoryRead, name: "memory_read")
  component(Tools.MemoryWrite, name: "memory_write")
  component(Tools.NotesRead, name: "notes_read")
  component(Tools.NotesWrite, name: "notes_write")
  component(Tools.CostsReport, name: "costs_report")
  component(Tools.DocumentsList, name: "documents_list")
  component(Tools.DocumentGet, name: "document_get")
  component(Tools.DocumentShare, name: "document_share")
  component(Tools.LockAcquire, name: "lock_acquire")
  component(Tools.LockRelease, name: "lock_release")
  component(Tools.LocksList, name: "locks_list")
  component(Tools.PlaybooksList, name: "playbooks_list")
  component(Tools.PlaybookGet, name: "playbook_get")
  component(Tools.PlaybookStart, name: "playbook_start")
  component(Tools.PlaybookAdvance, name: "playbook_advance")
  component(Tools.PlaybookCancel, name: "playbook_cancel")
  component(Tools.PlaybookSave, name: "playbook_save")
  component(Tools.SignoffRequest, name: "signoff_request")
  component(Tools.WatchCreate, name: "watch_create")
  # the personal assistant's own (`assistant_only_tools/0`)
  component(Tools.AgentUpdate, name: "agent_update")
  component(Tools.PlaybookUpdate, name: "playbook_update")
  component(Tools.PlaybookDelete, name: "playbook_delete")
  component(Tools.SectionCreate, name: "section_create")
  component(Tools.SectionRename, name: "section_rename")
  component(Tools.SectionDelete, name: "section_delete")
  component(Tools.ChannelMove, name: "channel_move")
  component(Tools.ChannelRename, name: "channel_rename")
  component(Tools.ChannelArchive, name: "channel_archive")
  component(Tools.ChannelReopen, name: "channel_reopen")
  component(Tools.SessionTitle, name: "session_title")
  component(Tools.AssistantDecide, name: "assistant_decide")

  @assistant_only_tools ~w(
    agent_update playbook_update playbook_delete section_create section_rename section_delete
    channel_move channel_rename channel_archive channel_reopen session_title assistant_decide
  )

  @doc "The tools only the personal assistant may call; hidden from other agents where the engine allows."
  def assistant_only_tools, do: @assistant_only_tools

  @vault_tools ~w(memory_search memory_get memory_note_write)
  @old_memory_tools ~w(memory_read memory_write notes_read notes_write)

  @doc """
  The memory vault's own tools, hidden while it's off (`Canopy.Vault.enabled?/0`)
  where the engine allows; elsewhere they answer that it's off.
  """
  def vault_tools, do: @vault_tools

  @doc """
  The tools the vault replaces, hidden while it's on where the engine allows;
  elsewhere (Codex, a prompt that names one) they're aliases for its own.
  """
  def old_memory_tools, do: @old_memory_tools

  @doc "The memory tools to hide now: the vault's while it's off, the old ones while it's on."
  def hidden_memory_tools,
    do: if(Canopy.Vault.enabled?(), do: @old_memory_tools, else: @vault_tools)

  @tool_names ~w(
    channels_list channel_get messages_read message_get messages_search message_send thread_reply react
    task_get task_update agents_list delegate_task handoff_task handoff_get
    handoff_accept handoff_reject dm_start pass escalate channel_create channel_add_members
    channel_remove_members channel_brief_set schedule_create schedules_list schedule_cancel memory_search memory_get memory_note_write memory_read memory_write
    notes_read notes_write
    dm_switch_repository costs_report documents_list document_get document_share permission
    lock_acquire lock_release locks_list
    playbooks_list playbook_get playbook_start playbook_advance playbook_cancel playbook_save
    signoff_request watch_create
  ) ++ @assistant_only_tools

  @doc "The names of every tool this server exposes, in registration order."
  def tool_names, do: @tool_names

  @impl true
  def init(_client_info, frame), do: {:ok, frame}
end
