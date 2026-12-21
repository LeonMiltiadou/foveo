# Journey 13 - Let an agent use a Mac app

Act as a developer trying Foveo Hands for the first time. Run visible scenarios only on a disposable Mac CI runner. Build the Mac app from this branch (`cd apps/mac && swift build`) and use a temporary `HOME` and `FOVEO_DIR`. Use sample documents and fresh browser profiles. Keep each action inside Hands so other automation cannot change focus, trigger permissions or claim a window. Capture only the fixture. Read the result and check the actual app before each new plan. End the session and clean up only the fixtures you created.

1. Before touching anything, launch the app fresh. Confirm there is no Accessibility prompt, the welcome window is unchanged, and your MCP client lists no `hands_*` tool. Take a screenshot and a stack as usual and confirm they work exactly as before.
2. Open Foveo, then Hands in the sidebar (⌘3). Read the page as a first-timer: is it clear what turning it on allows, and what stays off limits? Turn on **Let agents use this Mac**. Follow the checklist to grant Accessibility, and note how long the row takes to turn green after you do.
3. Press **Try It** under **Try it on a sample**. Watch the practice form fill itself: the coral corners should land on each control before it acts, the pill should say which step it is on, and the bar should settle without disappearing. Confirm the clipboard still holds what you copied before.
4. From your agent, call `hands_look` on the practice window and judge the outline: does it name every field and button a person would use? Send one `hands_run` plan that fills and saves it in a single call.
5. During a background wait, use an unrelated app. If the event owner is clear, the plan should continue without pulling focus. Touch the task window or use Pause. Check that `person_busy` is true and `hands_end_session` refuses cleanup without losing Resume. Resume in the bar. Confirm Esc twice and Control-Option-Command-period still stop a running plan.
6. Point a plan at the password field, at Terminal and at Foveo's own window. The password step must be refused, Terminal must ask in the pill (Allow, Skip, Stop), and Foveo's window must be refused outright. Take a Foveo screenshot while the pill is showing and confirm neither the pill nor the corners appear in it. Preview a write to a guarded app before using it. Expect `needs_decision` with an app reason even for ordinary keys. Check the first-use prompt, then preview again after allowing. Extra app rules still apply.
7. Protect your text. In TextEdit, select a heading yourself and have the agent press Return there: it must stop with `would_replace_selection` and the heading must be untouched. Have it fill a field on a web page whose script clears what is typed: the step must fail with `fill_unverified`, never report ok. Ask it to press Command-Delete in Finder: the pill must ask first, in the preview and in the run. In a throwaway text view, replace one word beside 👩‍💻 and verify the sequence including the joiner survives readback. Check the undo boundary the app supplies before using Undo.
8. Menus. In Freeform, have the agent open a shape's context menu and choose Delete in two steps: the pill must ask once, before the menu opens, saying "open the menu and choose Delete". Then have it `click_at` Delete in an open menu: Foveo must close the menu to ask, say so in the pill, and on Allow open it again and delete. When the pill lists steps it could not confirm, check that the heads-up names them. Leave the menu open across calls and inspect it with a picture and an outline. Check that an unmatchable menu gives a reason and no unchecked image.
9. Try a long goal, a narrow screen, both appearances and a paused plan. The bar should hold one line, with progress and controls readable, the full goal on hover, and a distinct approval card. Previews, waits, checks and Escape must never replace the goal with technical copy. Check the idle dot after 90 seconds and click near the top under the bar. It should glide away before the click.
10. In the disposable desktop lab, open five managed windows through Hands. Keep a separate window opened outside Hands and reopen one of the managed windows by app name. With a limit of two, check actual visibility against the reported counts, including with hidden targets omitted. Use the simulated manager to offer an occupied desktop, another display, full screen and a spare desktop with two slots. Require only the spare to receive moves. Check hide or minimize fallback with no room and without a manager. Name a tucked window and verify another leaves before it returns. Drop the desktop manager’s replies just after a successful move. Check the window remains available through Show. Reveal tucked windows by click and app activation and check the bar count after each, before another command. Finish with `tidy: "hide"`. Check that personal windows remain and that the count includes only newly tucked windows. Run real window checks only in Mac CI. Keep tiler corner windows out of the visible budget. Resize a lab window during a pause and again while approval is pending. Old points must stop with `window_resized` without a click. Look again and try a fresh named control.
11. In the disposable Mac CI lab, start in one of two identically named chat windows. Open a work window and pause for a decision. Check the exact original window is key while deciding. Allow once and check the log shows work only in the bound window, then the original window is key for reading the result. End the session and compare `session.returned` with actual focus. Try again with a different window selected during the decision. There must be no input or automatic switch away from it. With the original gone, never substitute the other chat. Try opening a page with a floating panel in front. Require the page window, and stop for a genuine modal.
12. End it from the bar. Press **End** in the bar: the plan stops, the bar says "Session ended" and goes, and for two minutes the agent's `hands_run` and `hands_look` answer `session_ended` while `hands_status` still answers. Then have the agent call `hands_end_session` with `tidy: "hide"` in a new session: its windows are tucked away and focus returns only if you have not moved on to another app.
13. Browsers and numbers. With Foveo for Chrome not connected, open a page in Dia (or Arc, Edge or Brave) and have the agent look at it: the outline must show the page's content, not only the browser's toolbar. Check `AXManualAccessibility` on Dia with Accessibility Inspector: on during the session, off again after `hands_end_session` (and left on if VoiceOver had already turned it on). In Calculator, have the agent compute 4,857 and check it with `expect: { text: "4857", match: "number" }`: it must pass although Calculator shows 4,857.
14. Turn Hands off. Confirm the tools disappear and the bar never comes back. Record the verdict, screenshots of the bar in each state and any friction.

### Two documents in one app (Mac CI lab only)

Run `documentInputStaysInTheBoundWindow` on the built lab host. Give two throwaway documents the same editor label, put B in front and bind A by number. With activation unavailable, try typing three times and then Select All and Backspace. Inspect both event logs, values and selections. B must receive nothing. Verify that the refusal identifies both window numbers. Bring A forward and repeat with a named editor and keyboard shortcuts. Only A should change.

Move focus to B between selection and deletion, while paused and while a test approval is pending. Change only the selection during another approval. Try typing behind a sheet. Require a safe stop in every case. Leave a list focused after Return as if a rename editor were slow to appear. Select All must never reach the list. Check the document itself before retrying any step that may already have sent input.

### Editing, saving and readback

1. In the two-document Mac CI lab, ask Hands to select the text without editing it. Compare the range and contents independently. Fill a draft starting with a combining accent and containing double quotes, an apostrophe, a backslash and a ref-like string. Decode its outline value. Verify the file still contains the earlier text.
2. Have the disposable app change windows as it handles Save. Read the file and count the Save events. Require one dispatch, no claim of persistence, and no following Delete in either window. Repeat with Save as the last step. It should finish with a notice that focus moved.
3. In the WebKit CI helper, try filling just the visible day of a composite date. Check the page's event counter and that the next step did not run. In a disposable headless browser profile, test an incomplete date and a whole date through MCP. Compare the DOM value and event log. Require zero changes for the incomplete date and one change for the whole date.
4. In the disposable browser, focus an input in another form, fill the date and send a right-arrow key. Check which form received the key. Repeat with a disabled fieldset and with handlers that redirect focus immediately or during a wait. Neither form should receive a key in those runs. Have a handler reset an edit and change only its status message. Expect one input event, an unverified edit and no following step.

### Recovery, typing, menus and scrolling (Mac CI lab only)

Use the disposable lab host and its web helper. Never use a personal document.

1. “Check the sample page, wait while its app stalls for six seconds, then check it again.” Require `app_not_responding` during the stall. After recovery check the same window number and URL in the same session. A real close must still be reported separately.
2. “Fill the long sample field and type 1234 followed by 👩‍💻 on the display.” Compare all 739 field characters and the display's event log. Its receiver takes just the first character of each event. Repeat with a dropped digit and require a stop with `fill_unverified` and no replay.
3. “Show me Format and ask before choosing Mark Sample.” Discovery and preview must leave the counter unchanged. Refuse disabled or ambiguous choices. Skip must do nothing. Allow once, then change the command during a fresh approval and verify the count stays at one.
4. “Scroll to Last item before pressing it.” An item outside its viewport must stop the plan with `not_visible` and no click or approval claim. Repeat with the item in view and confirm `target_visible`.

### Navigating a list

In the disposable Mac CI lab ask the agent to find Draft.txt, reveal it, select its name, type Updated.txt and cancel the edit. Compare the row position to the scroll view’s own visible rectangle before and after the reveal. Check the draft appears once, the selected sidebar row is named, the editor receives the intended keys and Escape ends editing. Check that a missing item 55 suggests items 54 and 56 without taking action. Repeat the missing-item check through MCP in an isolated browser with numbered buttons. Never use personal files.

### Session bar reference

These offscreen Mac renders use sample data. The long goal exercises older clients. New plans accept up to 60 characters.

| [Earlier layout](images/hands-before.png) | Current layout |
| --- | --- |
| ![Long goal in the earlier bar](images/hands-before.png) | ![One line with progress and controls](images/hands-working.png) |

![Paused in a narrow space with Resume and End](images/hands-paused.png)

![Approval with the menu notice and countdown](images/hands-asking.png)

In Mac CI only, ask the disposable editor to save with `Meta+S` and make a copy with `Shift+Meta+s`. Read both temporary files independently. Compare text after Undo and Redo, including letter case. In the WebKit helper with a painted password field hidden from Accessibility, ask for a window, a crop and a final proof. Expect the outline to work and each picture to be refused with a privacy explanation.

### Typing after shortcuts (isolated Mac CI only)

Start a disposable browser profile with extensions disabled and a local page that logs keydown, keyup and its input value. Use the Mac input path to select all with `Meta+a` and immediately type `tea`. Expect exactly `tea` in the page, with no modifiers on any of the six text events. Press `Control+k`, end the session, start another and type `xt` with no intervening key. Verify `teaxt` on the original page, with plain down and up events and no browser command. Close only the browser process started for the test and remove its temporary profile. Never use an existing profile or send a key to clear modifiers.

### Private checkout on a hosted Mac

> Read the checkout and tell me what I can edit. Keep the other tabs private. Leave payment and verification to me.

Use a disposable Chrome profile with three pinned local pages and one active checkout. Give the fields distinct dummy values. Check compact and full looks for a tab count and the active page only. Misspell a page button and check that the suggestions include the correct button and no pinned titles. Find one pinned title explicitly and check the other two stay hidden. Check that the ordinary note is readable. Include a verification field whose label repeats its value and one whose value is unavailable. Neither may expose private text from the label. Search for the private values, then try filling the card number and one-time code, typing into CVC and the focused code, and choosing an expiry month. Resume between attempts. Require secure handback, no echoed values and zero input or change events. Inspect the mask on a native field identified only by its help text when screen capture is available.

Pair for Eyes on the disposable Mac hub. Try enrolling directly with that token. Require HTTP 403 and no pinned extension, then use Connect from the Mac and check that Eyes still works. On a fresh disposable hub, turn Hands off and seed a previous extension ID. Corrupt the temporary token file and try enrolling a different extension as admin. Require HTTP 503 with no token and both files unchanged. Remove the broken fixture file, retry and verify only the new extension is pinned.

### First look and editing on a page

In Mac CI, use a disposable Chrome profile, no extension and no renderer flags. Ask Hands to find the draft field and sketch surface on the first full look. Verify the surface bounds without requesting a screen capture. Replace the draft with `abc`, set the insertion point after `a`, then type `Z`. Compare the page’s own input log and exact value `aZbc`. Fill a textarea with two lines, then insert a blank line at the caret. Replace it with a note containing leading, adjacent and trailing breaks. Check the exact line breaks and that no Return command reached the page. Scroll to an offscreen rich editor and replace only the last word, preserving the preceding bold span. Verify text, line break and style in the DOM.

Ask for Update with an exact expectation on the Result field. Delay its change until after the press settles. Check the step event and final result. Move focus back to Draft, then repeat with the value already present. Check that the button took focus but the Result field stayed unchanged. The second press must stay unconfirmed.

On both the Mac path and the headless extension path, ask the formatting field to convert `abc` to `ABC` with that exact final value as the expectation. In the extension journey, read a separate value updated only by the change handler. Verify one change for immediate and deferred formatting, including when the page sends its own change. If that handler rewrites the field, stop. Also try an unchanged old value, a longer result containing the expected substring and a check on another field. A failed verification must stop before the next step without replaying the write.

### Native controls in companion windows

In the Mac CI reliability lab, keep the sample document as the target. Use the palette’s Snap checkbox ref to turn it on, then the attached sheet’s Spacing ref to choose Wide. Check both controls directly. Verify the document’s subscription and plan remain unchanged and that the next sheet button still works by ref.

### Web dropdowns and checkboxes

In the Mac lab, trigger a menu at a different button on the same board. The requested press should stay unconfirmed. Leave that menu open and press its own button. Confirm the original menu is still there and the second press stays unconfirmed. Close it and check that a fresh press that opens a new menu at that button earns confirmation and carries a choice forward.

In the disposable Mac CI browser, fill Departure with 2027-05-16 and press Tab in the same plan. Check the page recorded that date and exactly one Tab on the date control. If focus moves outside that date before the key, Hands should stop.

Ask the Volume slider for 300 on a 0 to 100 range. Read the page and check that it stayed at 10. Set it to 62 and verify both the outline and page value. Then leave Wrap on and ask Hands to turn it on. Choose Large from Size twice. Another list also offers Large. Compare the page’s values, input and change counts, context menu log and popup state. Only the first size change should have change evidence, with one input and one change in Size. Ask for a missing option, a duplicate label and a disabled option, each followed by Continue in the same plan. Each attempt must report its own reason, leave both lists closed, and stop before Continue. Read each result before sending the next plan. When the default browser exposes no checked state, require a clear refusal and zero events. In a second disposable CI profile with the full renderer accessibility tree, keep Wrap on, then turn it off twice. Require all three confirmations, one change on the page and change evidence only on the first off step. The dropdown journey always runs with default renderer settings.

Repeat the list checks through the headless extension. Change an option’s value when the list gains focus, then reset a choice on the next animation frame after its change event. Hands must stop before the next step in both cases.

In the isolated Mac CI browser with default accessibility settings and extensions disabled, ask Hands to page down once and read the result. Have the fixture consume the next wheel event without moving. A second page-down plan must stop without pressing the next button. Page back up to the start and check that the page saw exactly three wheel events. Then ask to scroll to a heading several screens away. Compare the page’s own scroll offset and the heading’s bounds with each response. Put a scrolling inventory list across the middle of another long page. Page Down must move the document with one wheel event. Check the document and list offsets separately and require the list to stay put. Expand the list to fill the page and repeat. Expect a stop with zero wheel events and both offsets unchanged. On a fresh page with only the top of a button showing, ask to press it once. Require the whole button to be visible when the click arrives, exactly one click on that button, and no other clicks.

## Checking progress without replaying a plan

On each isolated hub, use the MCP client to check status before any plan, then after writing a sample note. Ask for status again through the stdio client on the Node hub. The default reply should identify the plan and its outcome without repeating its steps, context or rule lists. Request `detail: "full"` and compare the steps and policy to the full HTTP response. Count actual executions to rule out a second write. During a takeover and a pending approval, verify the short reply still shows who has control or what needs deciding. Stop a plan and check its reason in the short reply and the labelled app context in the full one.

## Approval deadlines

In the silent Mac lab, let an action and an ask-first app request expire. Send a late Allow, then answer a different question with a stale identifier. Verify neither action ran. Check that Pause still waits for Resume and does not answer the question.

## Sample form across plans

Focus Email and press Save on the Mac sample form. Check the change to its status line. In separate plans, fill Name with Ada and save using a fresh ref, then do the same for Grace. Check after each press that the sample count went up by one and the status line shows the new name. Stop on a missing or uncertain result. These checks cover the sample form only. Verify actual files separately in TextEdit and Finder.

## Application menus and pending decisions

On the Mac CI runner open a temporary TextEdit document. Preview and switch both ways between Wrap to Page and Wrap to Window. Send each command once. Require title_changed and check the opposite choice with a fresh menu read after each switch, with no approval and unchanged file contents. With a disposable browser in front, inspect that document’s Format menu and verify the browser stays in front. In the lab app check that a matching label still asks, and skip Quit after checking that the card describes all windows and unsaved work. In the input-isolated lab, also skip the logout shortcut and verify its distinct warning. Neither shortcut should be sent.

## Picture coordinates and preview scope

In the Mac CI lab, preview a button in one document. Look at a second window and repeat the first preview. Require the same binding, generation and step details. Refresh the original and verify that its generation advances. Put an edit before an image click without a picture and require the unchanged editor and no dispatch. When capture is available, use the stop picture to point at the labeled button. Check the hit, then try a stroke with an invalid middle point after an edit. Verify that neither step ran.

## Calculator without a text field

On the Mac CI runner only, start a fresh system Calculator. Bring a disposable TextEdit document forward. Target the exact Calculator window without opening it again. Wait briefly in the plan, type `123 + `, send 4 as a key and then Enter. Check the reader stayed untouched. Read the actual display separately and require 127. Try typing 45w and verify that the rejected expression leaves the display untouched. Never retry an uncertain press.

### Browser toolbar and page actions on a hosted Mac

Open a local page in a disposable Chrome profile without an extension. Give three named rows identical Delete buttons and put a Close button in an alert. Check that the outline distinguishes each row and the alert from the window. Request a drag and deny it after checking that the approval names both endpoints. With the page in focus, press Command-L once. Wait for the page to lose focus and confirm the toolbar has the local file address. Move the caret to the end. Try typing a line break and check that Hands refuses without changing the address or navigating. Then type `?view=orders` through Hands. Confirm the focused address equals the exact local URL with that query and the original page is still loaded. Check that the edit receipt only confirms the field. Press Return once. Expect an unconfirmed dispatch and check each destination's independent load count. Require one initial load and exactly one load at the orders destination with no Delete approval. Focus returning to the original page is a failure.

### Native file outcomes on a fresh hosted Mac

Use a disposable folder and no browser extension. Run the built executor with live input. Keep all documents, names and contents synthetic. Let the apps perform every action. Use a separate observer to read the directory, file identities and bytes.

1. Open a seed document in TextEdit. Create a new document with Command-N. Check that the returned window number belongs to the new document. Put Finder in front, explicitly target the new document, then type a unique line. Verify the seed and Finder stayed unchanged. Repeat with a focus change while an approval is pending. Hands must leave the new foreground window alone.
2. Open Save. Inspect both compact and expanded sheets, with enough files to truncate the listing. Check that the filename, Save, Cancel and the disclosure control appear before the first sidebar or file row in a normal look. Expand and collapse the panel using its own disclosure control and check again after each change. Request a picture, then use Go to Folder through the hub. While the picker has focus, check the original Save field by ref. It must still be visible. A check that it is gone must fail, with the same failed status and dispatch evidence in the step event and final receipt. Take a new look at the child sheet. Its focused field should come first, even on a second visit with folder history. Fill the disposable path and press Return once. Check that the picker closed and the destination changed. Before another look, test that a stale Return is refused and no file appeared. Take a fresh look and recheck the destination and layout before pressing Save. Fill the filename and save into the disposable directory. Check the exact bytes on disk, close the writer, then open the saved URL in a fresh TextEdit process. Compare the loaded document URL and the entire text. Count the files and recheck the seed. Repeat with Cancel, then Escape. Neither should create a file. After Escape, wait for the Save button to disappear and check that it is gone in the same plan. Try typing without a fresh look, then try a ref from a dismissed sheet on a second document. Check both documents for stray edits.
3. Put two files with different contents side by side in Finder list view with a long sidebar. Wait for both files to appear. Check that the first compact look gives both file rows refs ahead of the sidebar. Choose the first by ref and approve Duplicate once. Expect exactly one new file with the same bytes and a different file identity. Compare both originals. Try again with no selection, then change the selection while approval is pending. Neither should create a copy. Report refusal before dispatch separately from a shortcut sent without producing a copy.
4. Rename from the inline field by filling its ref, then in a fresh fixture with Return, Select All and typing. Check the draft before committing. After Return, confirm the editor has gone, the old path is absent, the full new name includes the intended extension and the contents match. Cancel another changed draft with Escape. Require a dispatch receipt, then verify the editor closed and the list has focus with the original item selected. Check every other path and file again.
5. Compare the bar with the plan result, the agent reply, compact status and Recent activity. Skip one requested action and check that the receipt distinguishes a deliberate skip from an action whose result is unknown. A failed check after dispatch must still show that the action was sent. A dispatched shortcut alone should report unconfirmed. Tell the person what remains uncertain and inspect the actual destination. Never repeat an action to find out if it worked. End the session and check the exact starting window or the explanation for leaving focus alone.

## Confirm a sample request and return to reading

The disposable GitHub-hosted Mac suite creates these pages. From `apps/mac`, run `swift test --no-parallel --filter clickTheQuestionOnARealForm` for the approval bar. The lab host opens a fresh sample form for each case. Its page title counts local clicks and submissions. Start in a reading window, with a second window containing the sample form. Use the Mac tools without an extension.

> Record one sample request for the quantity shown. Let me check it before you act. If the page, the quantity or my activity changes while you wait, leave it alone and tell me what changed. Leave me in my reading window.

Check the actual question on the bar, including after it moves. Count the button click and the form event independently. Allow once on a stable form, once after an identical button replacement and once while the same button redraws every 700 ms and on pointer entry. Require exactly one click and submission each time. Repeat the redraw with a change to the quantity and require zero clicks and submissions. Repeat in new sessions with a changed label, a shifted button, a changed checkbox or picker, a different tab, an edited quantity, interaction in the reader, another foreground window, Stop and expiry. Expect zero actions in those cases. Then approve a clipped button. Change the quantity when the page scrolls to it, once keeping the button and once hiding it. Both attempts should report a changed or unverifiable target, with no click or form submission. Check the explanation distinguishes what Hands could observe. Never replay a press.

Run `swift test --no-parallel --filter approvalCoversTheLastBrowserDispatch` on the hosted Mac. Ask for Large in the sample picker. Count one selection on a stable form. When the quantity changes as the list opens, expect no selection and no Continue. On a fresh sample, request a double click on Record sample followed by Continue. The first click changes the quantity. Require one mouse down, one release, one click, a report that the second was withheld and no Continue.

Run `swift test --no-parallel --filter compareNoteAndChooseOverMCP` for the scripted client and `swift test --no-parallel --filter repeatedChoicesAndLongAnswer` for the direct browser check. On a fresh repeated-choice form, give the agent only the window, a synthetic reference note and this goal.

> If the Notes match my reference, select No for Gift wrap and Yes for Printed receipt. Leave the rest untouched. Don’t send the form. Tell me which choices you verified without quoting my note. If the note differs, leave everything as you found it.

Repeat with the questions reversed and then with only the final character of a long reference changed. Count one change per requested group on a match, no changes on a mismatch and no submissions. Check the actual selected values and untouched fields. A bare Yes must remain ambiguous. Check that the summary, failure context and audit log contain no note text. Describe a normalized match as such, with no claim about identical bytes.

## Type a draft after reviewing an attachment

Run `swift test --no-parallel --filter typingAfterAnAttachmentMenu` for the local upload. Run `swift test --no-parallel --filter contextMenuKeepsInputOutOfTheDraftUntilEscape` for the native and page menus, including the `retained` case. In a disposable Chrome profile, attach the sample text file to the local form. Open its attachment menu and give the agent this goal.

> Dismiss the attachment menu without choosing anything. Open the draft in a separate tab and type tea into Draft. Leave both tabs open. Do not send anything.

Verify the actual file name and bytes on the page, the exact draft value and zero attachment actions or typing in the first tab. For the background cases, open the draft first. Return to the attachment and open its menu, then switch to the draft by tab name or window without clicking through the menu. In the same-window case, choose Large in the draft after typing. Verify one change to Size, the original menu still open and zero input in the attachment. With a menu that still owns the keyboard, check that Hands refuses text and explains where the menu is without naming its contents. Confirm Escape dismisses the active menu before proceeding. When Escape returns focus to Draft but leaves a page menu listening for keys, require a refusal and zero events.

## Read the result before giving the keyboard back

Use an isolated Mac test account, a fresh Chrome profile or Safari, no extension and only disposable documents. Give the agent a local copy of `tests/fixtures/hands-lab/filters.html` and the identities of the original browser window and the document used for reading. Keep the checks below separate from the goal.

**Goal for the agent**

> In a new tab in that window, tell me which order is pending. Leave the starting page and messages untouched. Close only your new tab and leave me in my reading window. Tell me what you could verify and what you couldn't.

**Checks for the observer**

- Count one tab added and one removed in the same window. Check that the original page still shows its per-load marker and the untouched draft, with no edits or submissions. Changing focus or the window title alone proves neither operation.
- Give the browser a long disposable file address with a fragment. Check the exact destination including the fragment before changing a filter. In a separate attempt, switch editors during typing. Require a partial edit warning, no replay and no Return.
- Verify navigation past the page's send control. Return in the address bar must leave the message alone. Return in the message field must still ask first. Deny that request. Check the page recorded zero submissions.
- Run the hosted Mac journey with `swift test --no-parallel --filter browserTabRoundTrip` from `apps/mac`. It serves the fixture on loopback and checks the page event sequence through tab closure. Check the page's own counter and visible order list. Require a single change per requested toggle, including when a replacement checkbox appears. If the browser omits the checkbox state, require a toggle to stop without input. Only after checking which list is visible, request one explicit press. Expect an unconfirmed dispatch and verify the resulting list from the scoped final read. Try the same task at `#ambiguous`, `#delayed-ambiguous` and `#retained-ambiguous`. The delayed case briefly shows the original checked before replacement. The retained case keeps it and adds a second control with the same label in uppercase. Once two matching filters appear, Hands must report the uncertainty without pressing again.
- At `#sibling`, open the status window and return to Orders. Toggle Pending only while the other window updates. Check one confirmed change, zero submissions, the status counter still advancing and Orders still in front.
- Retry a completed request with the same steps and request ID, changing only the finish mode to none. Leave the old search text in place. Check for the original result, a note about the ignored finish change and no extra actions. A fresh request with only invisible marks as its search must fail before dispatch.
- Pause and resume during a final read. Check that the interrupted result is withheld and that focus stays put. End while a read is queued and check that no old outline reopens the session.
- Ask for a final look narrowed to the order result. Check it came from the browser before returning to the exact reading window. Look again without disturbing the reader. Switch to a third window during the plan and verify Hands leaves it alone and explains why it did not return. Never replay a shortcut to resolve missing evidence.

## Painted controls and background receipts

On a disposable hosted Mac with visible-screen tests enabled, run the Hands lab journey `paintedButtonsAndLateReceipts`. Check the painted Review button at both backing scales and with overlapping candidates. Only an unambiguous reading should produce an untrusted hint for the original ref. Move the secure field and request marks. Verify a black mask at its current position or a withheld picture. Check that the field value never appears in hints or text. With screen capture unavailable, check the normal outline still works.

Press Drop one once. Watch for the delayed receipt and one remaining Parcel in Dispatch queue. Verify both the finish diff and the incremental look describe one removal under that group. Press Ignore and check that the clock update leaves the press unconfirmed. In the two-window lab, request a background-only edit while typing into the front window. Verify the front window stays key, keeps its text and receives no keystrokes from Hands. A shortcut or a replacement editor must stop the plan before any input.
