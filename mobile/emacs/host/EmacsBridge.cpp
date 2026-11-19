/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "EmacsBridge.h"

#include "gfxPlatform.h"
#include "js/JSON.h"
#include "mozilla/ClearOnShutdown.h"
#include "mozilla/StaticPtr.h"
#include "mozilla/WidgetUtils.h"
#include "mozilla/dom/ScriptSettings.h"
#include "mozilla/widget/HeadlessWidget.h"
#include "nsPIDOMWindow.h"

using namespace mozilla;
using namespace mozilla::widget;

static StaticRefPtr<nsIEmacsHostSink> sSink;

bool EmacsEventDispatcher::HasEmbedderListener(const nsAString& aEvent) {
  return !!sSink;
}

nsresult EmacsEventDispatcher::DispatchToEmbedder(
    JSContext* aCx, const nsAString& aEvent, JS::Handle<JS::Value> aData,
    nsIGeckoViewEventCallback* aCallback) {
  nsCOMPtr<nsIEmacsHostSink> sink = sSink.get();
  if (!sink) {
    return NS_OK;
  }
  dom::AutoNoJSAPI nojsapi;
  return sink->OnEvent(mName, aEvent, aData, aCallback);
}

NS_IMPL_ISUPPORTS(EmacsView, nsIGeckoViewEventDispatcher, nsIGeckoViewView)

NS_IMETHODIMP
EmacsView::GetInitData(JSContext* aCx, JS::MutableHandle<JS::Value> aOut) {
  return JS_ParseJSON(aCx, mInitData.get(), mInitData.Length(), aOut)
             ? NS_OK
             : NS_ERROR_FAILURE;
}

NS_IMPL_ISUPPORTS(nsEmacsBridge, nsIGeckoViewEventDispatcher,
                  nsIGeckoViewBridge, nsIEmacsHost)

NS_IMETHODIMP
nsEmacsBridge::GetDispatcherByName(const char* aName,
                                   nsIGeckoViewEventDispatcher** aResult) {
  AssertIsOnMainThread();
  RefPtr<EmacsEventDispatcher> dispatcher =
      mNamed.LookupOrInsertWith(nsDependentCString(aName), [&] {
        return MakeRefPtr<EmacsEventDispatcher>(nsDependentCString(aName));
      });
  dispatcher.forget(aResult);
  return NS_OK;
}

NS_IMETHODIMP
nsEmacsBridge::GetSink(nsIEmacsHostSink** aSink) {
  NS_IF_ADDREF(*aSink = sSink);
  return NS_OK;
}

NS_IMETHODIMP
nsEmacsBridge::SetSink(nsIEmacsHostSink* aSink) {
  AssertIsOnMainThread();
  if (!sSink) {
    ClearOnShutdown(&sSink);
  }
  sSink = aSink;
  return NS_OK;
}

NS_IMETHODIMP
nsEmacsBridge::ViewOf(mozIDOMWindowProxy* aWindow, uint32_t* aView) {
  if (!gfxPlatform::HostPresentsFrames()) {
    *aView = 0;
    return NS_OK;
  }
  // Headless: every top-level widget is a HeadlessWidget.
  nsCOMPtr<nsIWidget> widget =
      WidgetUtils::DOMWindowToWidget(nsPIDOMWindowOuter::From(aWindow));
  *aView = static_cast<HeadlessWidget*>(widget.get())->HostView();
  return NS_OK;
}

NS_IMETHODIMP
nsEmacsBridge::ForceClose(mozIDOMWindowProxy* aWindow) {
  const nsCOMPtr<nsPIDOMWindowOuter> window =
      nsPIDOMWindowOuter::From(aWindow);
  window->ForceClose();
  return NS_OK;
}

NS_IMETHODIMP
nsEmacsBridge::CreateView(const nsACString& aName, const nsAString& aInitData,
                          nsIGeckoViewView** aResult) {
  RefPtr<EmacsView> view = new EmacsView(aName, aInitData);
  view.forget(aResult);
  return NS_OK;
}
