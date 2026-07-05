<!-- CODEX_POPUP_DESIGN_START -->
## Global Codex Popup Design

Whenever continuing a task requires any answer from the user, use the shared custom popup instead of asking directly in chat. This rule applies across every project and working directory to choices, confirmations, paths, names, missing facts, and free-form responses.

* Always run the popup with a long command timeout:
  `powershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "{{CODEX_ALERT_PATH}}" -Mode Prompt -Title "<title>" -Message "<question>" -OptionsText "<option 1>||<option 2>" -AllowText`
* Separate choices with `||`. Omit `-OptionsText` for free text only. Omit `-AllowText` when the listed choices are exhaustive.
* Do not use `request_user_input` for ordinary user questions or confirmations; its native UI bypasses this design.
* Treat the popup JSON output as the user's answer. Exit code `2` means cancellation.
* All agent-created popup interfaces must be implemented as a mode of the shared script and reuse its dark spectrum modal design. Do not create separate MessageBox, default WinForms, Tkinter, PowerShell choice, or default WPF popup interfaces.
* Do not duplicate built-in permission or security approval dialogs.
* Only if the custom popup fails or no interactive Windows desktop is available, state `Popup unavailable; falling back to chat input.` and ask in chat.
<!-- CODEX_POPUP_DESIGN_END -->
