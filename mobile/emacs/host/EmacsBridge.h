/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef mozilla_widget_EmacsBridge_h
#define mozilla_widget_EmacsBridge_h

#include "mozilla/widget/EventDispatcherBase.h"
#include "nsIEmacsHost.h"
#include "nsRefPtrHashtable.h"
#include "nsString.h"

namespace mozilla::widget {

// A dispatcher whose embedder side is the host channel's sink.
class EmacsEventDispatcher final : public EventDispatcherBase {
 public:
  explicit EmacsEventDispatcher(const nsACString& aName) : mName(aName) {}

  bool HasEmbedderListener(const nsAString& aEvent) override
      MOZ_REQUIRES(sMainThreadCapability);
  nsresult DispatchToEmbedder(JSContext* aCx, const nsAString& aEvent,
                              JS::Handle<JS::Value> aData,
                              nsIGeckoViewEventCallback* aCallback) override
      MOZ_REQUIRES(sMainThreadCapability);

 private:
  ~EmacsEventDispatcher() = default;

  const nsCString mName;
};

class EmacsView final : public nsIGeckoViewView {
 public:
  NS_DECL_ISUPPORTS
  NS_DECL_NSIGECKOVIEWVIEW
  NS_FORWARD_NSIGECKOVIEWEVENTDISPATCHER(mDispatcher->)

  EmacsView(const nsACString& aName, const nsAString& aInitData)
      : mDispatcher(new EmacsEventDispatcher(aName)), mInitData(aInitData) {}

 private:
  ~EmacsView() = default;

  const RefPtr<EmacsEventDispatcher> mDispatcher;
  const nsString mInitData;
};

}  // namespace mozilla::widget

class nsEmacsBridge final : public nsIGeckoViewBridge, public nsIEmacsHost {
 public:
  NS_DECL_ISUPPORTS
  NS_DECL_NSIGECKOVIEWBRIDGE
  NS_DECL_NSIEMACSHOST
  NS_FORWARD_NSIGECKOVIEWEVENTDISPATCHER(mDispatcher->)

 private:
  ~nsEmacsBridge() = default;

  const RefPtr<mozilla::widget::EmacsEventDispatcher> mDispatcher{
      new mozilla::widget::EmacsEventDispatcher(""_ns)};
  nsRefPtrHashtable<nsCStringHashKey, mozilla::widget::EmacsEventDispatcher>
      mNamed;
};

#endif  // mozilla_widget_EmacsBridge_h
