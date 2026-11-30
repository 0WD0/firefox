/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * Asks the host whether to keep the login a page was given, and keeps it in
 * Gecko's own login manager as the desktop's LoginManagerPrompter does;
 * GeckoView's LoginStorageDelegate hands the login to the embedder instead,
 * and here Gecko has the storage, which is what sync reads.
 *
 * The questions are prompts of the page's session (GeckoView:Prompt), and
 * no password is in them:
 *   {type: "Emacs:Login:Save", origin, username, change}
 *       CHANGE says that a saved login gets a new password.  The answer is
 *       {save: true}, or {never: true} to stop asking for ORIGIN.
 *   {type: "Emacs:Login:Choose", origin, usernames}
 *       Which of the saved logins gets the new password, when the page did
 *       not say; the answer is {index}.
 */

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  GeckoViewPrompter:
    "moz-src:///mobile/shared/components/geckoview/GeckoViewPrompter.sys.mjs",
});

async function update(login, newLogin) {
  const now = Date.now();
  const bag = Cc["@mozilla.org/hash-property-bag;1"].createInstance(
    Ci.nsIWritablePropertyBag
  );
  bag.setProperty("formActionOrigin", newLogin.formActionOrigin);
  bag.setProperty("origin", newLogin.origin);
  bag.setProperty("password", newLogin.password);
  bag.setProperty("username", newLogin.username);
  bag.setProperty("timePasswordChanged", now);
  bag.setProperty("timeLastUsed", now);
  bag.setProperty("timesUsedIncrement", 1);
  await Services.logins.modifyLoginAsync(login, bag);
}

export class EmacsLoginPrompter {
  classID = Components.ID("{0c1b2a7e-5d7a-4c55-9b0e-6a2f7f0f3b61}");
  QueryInterface = ChromeUtils.generateQI(["nsILoginManagerPrompter"]);

  #ask(browser, message, answered) {
    const prompt = new lazy.GeckoViewPrompter(browser.documentGlobal);
    prompt.asyncShowPrompt(message, answer => answer && answered(answer));
    return { dismiss: () => prompt.dismiss() };
  }

  #save(browser, login, change, save) {
    return this.#ask(
      browser,
      {
        type: "Emacs:Login:Save",
        origin: login.origin,
        username: login.username,
        change,
      },
      answer => {
        if (answer.never) {
          Services.logins.setLoginSavingEnabled(login.origin, false);
        } else if (answer.save) {
          save();
        }
      }
    );
  }

  promptToSavePassword(browser, login, dismissed = false) {
    // The desktop only shows its key icon for these, without asking.
    if (dismissed) {
      return { dismiss() {} };
    }
    return this.#save(browser, login, false, () =>
      Services.logins.addLoginAsync(login)
    );
  }

  promptToChangePassword(browser, oldLogin, newLogin, dismissed = false) {
    if (dismissed) {
      return { dismiss() {} };
    }
    return this.#save(browser, newLogin, !!oldLogin, () =>
      oldLogin ? update(oldLogin, newLogin) : Services.logins.addLoginAsync(newLogin)
    );
  }

  promptToChangePasswordWithUsernames(browser, logins, newLogin) {
    this.#ask(
      browser,
      {
        type: "Emacs:Login:Choose",
        origin: newLogin.origin,
        usernames: logins.map(login => login.username),
      },
      ({ index }) => {
        const chosen = logins[index];
        const login = newLogin.clone();
        login.username = chosen.username;
        login.usernameField = chosen.usernameField;
        update(chosen, login);
      }
    );
  }
}
