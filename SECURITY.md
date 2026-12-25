# Security

Report a vulnerability privately through **Security → Report a vulnerability** on the
repository if available, or contact the maintainer privately. Include the Wingsuit version,
macOS version and a small example using fictional data. Leave out keys, account details,
personal screenshots and full chat logs.

## What to report

- Screen text, a document or a model reply being treated as a new user request or approval.
- An action reaching the wrong app or field, or using a decision from another task.
- An unrequested terminal command executing, a reviewed command changing, or a later command
  continuing after a refusal.
- Unintended access to a protected field or app, or a capture outside the selected scope.
- Keys, screenshots, notes or conversation history being exposed to an unintended recipient.

## Before you enable control

Wingsuit can act with your account’s privileges. It starts in **Active**. Try harmless data first, or use **Preview Only** to see actions without performing them.
Screen content and model replies can contain misleading instructions. Check the app, recipient
and effect on each approval. Labels and focus checks can fail.
Each action review covers one action. Ordinary clicks, single-line typing, Space and Return can proceed on an unchanged
target with an unknown effect. If an app hides the editor, letters can trigger shortcuts.
Wingsuit checks for a stable window and withholds a trailing Return when it cannot verify the text. A custom button or shortcut can send, purchase or delete before
Wingsuit recognizes the consequence. Keep sensitive apps and real payment flows out of tests.
Wingsuit leaves recognized final purchases to you. Recognized permanent deletions require a direct click in the active app and a separate click on Wingsuit’s approval. Voice, keyboard shortcuts and drags cannot approve them. Terminal Return
has [separate checks](#terminal-commands).

Anyone near a listening microphone can speak. Echo cancellation
does not identify the speaker. Use typed input in shared spaces.

Press **Esc twice within a second** to stop a task. Input pauses can end automatically.
Stopping cannot retract data, undo a click or terminate a running command.

Turn off **General → Close Task Windows When Finished** to leave temporary work visible.
Cleanup checks the identity and state of windows and tabs opened during this task. Report any
existing window, draft or requested result closed unexpectedly.

## Terminal commands

Wingsuit can type a single line at a custom terminal prompt. Return is a separate action.
When the prompt or line is unreadable, check it yourself before approving Return.
A detected change of focus or command cancels that attempt.

An explicitly requested command can run without further approval if it matches your words.
Matching allows limited dictation variations. For a mixed request the model must also identify
the verified line as requested. Other verified lines require approval. Check the working directory,
aliases and command effects yourself. Verifying the line cannot establish safety or successful execution.

## Data sharing

- **Main model.** Cloud providers can receive transcribed speech, recent chat, custom instructions, owner memory, task records, screenshots, visible controls and tool results. Chat only and Preview only can still send data. **Work Without the Cursor** can also read the controls and words of an open app behind the front one. **Front app only** limits screenshots and keeps Wingsuit to the front app. Sensitive content in the selected app remains visible.
- **Personal skills and research.** The planner receives personal skill titles and can request their contents. Keep secrets out of filenames and guides. A guide or web page cannot approve an action. The research tool checks visible article excerpts locally and saves findings, excerpts and source links in task records. A matching passage cannot guarantee that a summary is correct.
- **Local servers.** Wingsuit discovers LM Studio and Ollama on loopback ports 1234 and 11434 respectively. It checks for cloud-backed Ollama models, but any local server can log or relay requests. Check its configuration. Model downloads, web searches and actions in connected apps can use the network.
- **Fast model.** You choose Fast separately for each Main model. Selecting a cloud Fast model can send your request, the candidate target and relevant prior navigation to that provider even with local Main. Passive checks send structural changes without labels. Fast receives no screenshots or chat history. Only local pairs can delegate note formatting and correction handling, which may include dictated text and answers. Each provider authenticates with its own key.
- **Speech.** Kokoro, Pocket TTS and Supertonic 3 play locally. Installing Kokoro downloads a checksum-verified archive from GitHub. Installing Pocket or Supertonic contacts Hugging Face. Muse uses a separate speech key and a new connection for each passage. Optional speech services receive reply or preview text, including anything sensitive in it. Speech requests exclude microphone audio and screenshots. Keys are stored in Keychain. Check any custom endpoint before use.
- **Camera.** Active mode can send one image per owner camera request and its clarification to Main in a separate call without tools, chat history or screenshots. The text result returns to the task. Provider retention policies apply. **Settings → Permissions → Camera** decides who may receive a photo. **Ask Each Time**, the default, asks before each task’s first photo. **Chosen Models** skips that review only for the provider, endpoint and model you tick, and other models still ask. **Any Model** skips it for every model you use, including ones you add later. **Off** refuses every request. Switching Main keeps the setting. The model cannot change it. macOS camera access is separate and always required.
- **Local records.** `History.md`, `steps.jsonl`, `Tasks.json` and `Memory.txt` under `~/Library/Application Support/Wingsuit/` are plain text with owner-only permissions. Processes running as you may read them. **Voice → Save My Dictations**, off by default, keeps each spoken turn as an unencrypted recording and text file under `Dictations/` there, including anyone else the microphone heard. Saved screenshots and clips remain at their chosen destination when you clear history. Screenshots and clips use your chosen folder unless you request a built-in destination. Still screenshots ask once per task for the same app, display, region and destination. **Allow** binds future saves to the chosen directory and screen scope. Other destinations and video clips require review. **Ask Each Time** revokes the saved permission. Tool receipts omit custom paths. A synced folder may upload captures to another service. Saving a file does not attach or send it. Separate model observations can still include the same visible content.
- **Task records.** Active runs store owner turns, clarification answers, deadlines, status and evidence. Avoid entering secrets. After restart only an explicit resume can continue paused work. A new review is required for memory suggestions.
- **Activity review.** Chats can include your exact task parts, the declared purpose of an action and the observed result. These entries can help trace a mistake. They cannot establish what an app did off screen or prove that the intended outcome occurred.
- **Optional replay.** **Permissions → Offline Task Review → Save the Next Active Task** saves unencrypted pictures, controls, requests, model steps, results and optional reviews under `TaskReplays/`. A screenshot can expose text hidden elsewhere. Leave recording off for sensitive tasks.
- **Deletion.** Deleting one chat removes its uniquely linked task data. Shared or older records may remain. **Chats → Delete All** also removes step logs, task records and recordings, including items outside a search. Manage memory, instructions, personal skill files, saved dictations and provider records separately.
