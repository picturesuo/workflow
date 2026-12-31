# Agent setup runbook

This runbook lets a local coding agent install and verify WorkFlow without receiving or printing the user's secrets.

## Security boundary

- Never ask the user to paste an AWS or other provider key into chat, a terminal command, an environment variable, a source file, or a GitHub secret for normal app use.
- Never read or print WorkFlow Keychain items.
- The agent may navigate to WorkFlow's **Settings → AI**; the user types the key into the secure field and selects **Save & Test**, or picks **ChatGPT plan** as the provider, chooses **Continue with ChatGPT** and signs in in their own browser.
- Never read, print, or copy the ChatGPT sign-in, the browser's sign-in reply, or the loopback callback address it opens.
- Apple-account, Keychain, Microphone, Accessibility, and Input Monitoring dialogs remain user-confirmed steps.

## Agent procedure

1. Verify the machine is Apple Silicon with macOS 14 or newer and that `git` and `xcodebuild` are available.
2. Clone the repository:

   ```bash
   git clone https://github.com/picturesuo/WorkFlow.git
   cd WorkFlow
   ```

3. Check that the tests pass. The [Build Check](https://github.com/picturesuo/WorkFlow/actions/workflows/build.yml) workflow runs them on GitHub for every push to `master`, so for an unchanged clone read its result for your commit. If you changed the code, run them here. They never touch WorkFlow's preferences or add a row to Accessibility or Input Monitoring, and they delete the settings, folders and caches they made:

   ```bash
   ./Scripts/test.sh
   ```

   It prints each test as it runs, and a test that skips itself says why. The script names the tests it leaves out because they take over the Mac. A pass does not prove that a real microphone, shortcut, paste, or provider works; steps 6 to 12 check those with the user.

4. Install the app. The WorkFlow wave icon is already included in the repository:

   ```bash
   ./Scripts/install-local.sh
   open /Applications/WorkFlow.app
   ```

5. On macOS 26 or newer, the installer may reuse the exact trusted signer from a working WorkFlow or earlier Chat installation. If it reports no acceptable identity, direct the user to Xcode → Settings → Accounts → Manage Certificates → `+` → Apple Development. Retry only after the user completes that step.
6. Ask the user to approve WorkFlow under Microphone and Accessibility. Input Monitoring is also required when the user selects `Fn` or another single-modifier shortcut. Upgrades must re-grant these permissions because macOS ties them to the old app identity. Do not automate privacy approval.
7. Verify `WorkFlow.app` is running, its visible version is current, and its bundle identifier is `com.picturesuo.WorkFlow`. For an upgrade, confirm preferences and History were copied from the legacy identity; never delete the legacy data automatically.
8. Have the user perform one short dictation with their selected shortcut in a disposable text field. Confirm the newest spoken text appears and History contains the same result.
9. Set **Technical** in the WorkFlow menu-bar menu and have the user dictate a verbose technical request. Confirm History labels it Technical and, once its active speech is measured, shows its time saved and how many times faster than the assumed typing speed. Repeat with Homework only when the user wants to validate long-form behavior; do not fabricate samples in their History.
10. To use a ChatGPT plan, open **Settings → AI**, pick **ChatGPT plan** as the provider, let the user choose **Continue with ChatGPT**, sign in, and select **Test**. For Claude plan credits, Bedrock, OpenAI, Anthropic, or Azure OpenAI, pick it as the provider there, let the user enter the key, then let the user choose **Save & Test**. For Azure, the user also enters the resource endpoint and deployment name. Confirm a successful status with token counts. Leave the key field blank in all captured logs and screenshots.
11. To verify Writing mode or learning, let the user select **Writing** (or another mode), dictate into a disposable document, edit it, then paste the whole finished document into **Learn** in the main window's sidebar, pick that mode or filter next to **For**, and select **Suggest rules**. Review the destination before sending. Confirm any suggested rules appear for **Keep** or **Skip**, and that the learned preferences and kept rules are listed on that mode's or filter's page under **Filters**. Do not fabricate samples in their History.
12. To verify custom filters, let the user create one with **New filter** on the **Filters** overview (for example the **Everyday with digits** starter, which turns on **Write quantities as digits**), select it in the menu bar's **Filter** menu without restarting, and dictate a sentence of more than 8 words with a spoken quantity such as "fifteen percent": a dictation of 8 words or fewer skips AI cleanup, and History then shows Short · AI skipped instead of the filter name. Confirm the result shows 15% and History labels it with the filter name. Do not fabricate samples in their History. To verify AI drafting, let the user type a request on the New filter page (and optionally add a sample file), choose **Draft**, review the draft, try a sentence, and choose **Save filter**.
13. To make a filter for the user from their finished work, follow [AGENT_FILTERS.md](AGENT_FILTERS.md): write one `.workflowfilter` file and open it with WorkFlow, then let the user review it and choose **Save filter**.

## Definition of done

- `/Applications/WorkFlow.app` launches and remains available in the menu bar.
- The app has Microphone and Accessibility permissions, plus Input Monitoring when a single-modifier shortcut is selected.
- A short hold/release with the selected shortcut produces the newest transcript in the original target.
- The same transcript appears in History and remains available on the clipboard.
- The dictation filter is selectable from the main window's toolbar and the menu bar; new dictations show time saved and how many times faster than the assumed typing speed, by estimated active speech, never token ratios.
- If remote cleanup is requested, the in-app connection test passes and the $0.25 monthly estimated-cost stop is enabled.
- No credential appears in shell history, process arguments, source control, logs, or agent conversation.
