/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "windowsnetworkwatcher.h"

#include <powrprof.h>

#include <QNetworkInformation>
#include <QScopeGuard>

#include "core/utils/networkUtilities.h"
#include "leakdetector.h"
#include "logger.h"
#include "networkwatcherimpl.h"
#include "platforms/windows/windowsutils.h"

#pragma comment(lib, "Wlanapi.lib")
#pragma comment(lib, "windowsapp.lib")

namespace {
Logger logger("WindowsNetworkWatcher");

constexpr const wchar_t* powerWindowClass = L"PowerMonitorClass";

// After a wake-up the network needs a moment. How soon to look for it, and how soon to look again.
constexpr int wakeupDelayMsec = 3000;
constexpr int wakeupRetryMsec = 2000;

// Windows calls this on a thread of its own, so it only passes the notice on to the thread of the window.
ULONG CALLBACK powerCallback(PVOID context, ULONG type, PVOID setting) {
  Q_UNUSED(setting);
  PostMessage(static_cast<HWND>(context), WM_POWERBROADCAST, type, 0);
  return ERROR_SUCCESS;
}
}

WindowsNetworkWatcher::WindowsNetworkWatcher(QObject* parent)
    : NetworkWatcherImpl(parent), m_wakeupTimer(this) {
  MZ_COUNT_CTOR(WindowsNetworkWatcher);

  m_wakeupTimer.setSingleShot(true);
  connect(&m_wakeupTimer, &QTimer::timeout, this, &WindowsNetworkWatcher::reportWakeup);
}

WindowsNetworkWatcher::~WindowsNetworkWatcher() {
  MZ_COUNT_DTOR(WindowsNetworkWatcher);

  if (m_powerNotification) {
    UnregisterSuspendResumeNotification(m_powerNotification);
  }
  if (m_powerWindow) {
    SetWindowLongPtr(m_powerWindow, GWLP_USERDATA, 0);
    DestroyWindow(m_powerWindow);
    UnregisterClass(powerWindowClass, GetModuleHandle(NULL));
  }

  if (m_wlanHandle) {
    WlanCloseHandle(m_wlanHandle, nullptr);
  }
}

LRESULT WindowsNetworkWatcher::PowerWndProcCallback(HWND hwnd, UINT uMsg, WPARAM wParam, LPARAM lParam) {
  auto obj = reinterpret_cast<WindowsNetworkWatcher*>(GetWindowLongPtr(hwnd, GWLP_USERDATA));
  if (!obj){
    return DefWindowProc(hwnd, uMsg, wParam, lParam);
  }
  switch (uMsg) {
  case WM_POWERBROADCAST:
    // This one comes after every sleep. PBT_APMRESUMESUSPEND follows it only when a person is there, maybe much later.
    if (wParam == PBT_APMRESUMEAUTOMATIC) {
        obj->onResumed();
    }
    break;
  default:
    return DefWindowProc(hwnd, uMsg, wParam, lParam);
  }
  return 0;
}

void WindowsNetworkWatcher::initialize() {
  logger.debug() << "initialize";

  // First, and on its own: it must also work on a computer without Wi-Fi.
  watchPower();

  DWORD negotiatedVersion;
  if (WlanOpenHandle(2, nullptr, &negotiatedVersion, &m_wlanHandle) !=
      ERROR_SUCCESS) {
    WindowsUtils::windowsLog("Failed to open the WLAN handle");
    return;
  }

  DWORD prefNotifSource;
  if (WlanRegisterNotification(m_wlanHandle, WLAN_NOTIFICATION_SOURCE_MSM,
                               true /* ignore duplicates */,
                               (WLAN_NOTIFICATION_CALLBACK)wlanCallback, this,
                               nullptr, &prefNotifSource) != ERROR_SUCCESS) {
    WindowsUtils::windowsLog("Failed to register a wlan callback");
    return;
  }

  logger.debug() << "callback registered";
}

void WindowsNetworkWatcher::watchPower() {
  WNDCLASS wc = { 0 };
  wc.lpfnWndProc = &WindowsNetworkWatcher::PowerWndProcCallback;
  wc.hInstance = GetModuleHandle(NULL);
  wc.lpszClassName = powerWindowClass;

  if (!RegisterClass(&wc)) {
    WindowsUtils::windowsLog("Failed to register the power window class");
    return;
  }

  m_powerWindow = CreateWindowEx(0, powerWindowClass, L"Power Monitor", 0, 0, 0, 0, 0, NULL, NULL, GetModuleHandle(NULL), NULL);
  if (!m_powerWindow) {
    WindowsUtils::windowsLog("Failed to create the power window");
    return;
  }
  SetWindowLongPtr(m_powerWindow, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(this));

  // This runs in a service, and the broadcast that windows of the user get does not reach the windows of a service.
  // So Windows is asked for the notice directly.
  DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS parameters = { 0 };
  parameters.Callback = powerCallback;
  parameters.Context = m_powerWindow;
  m_powerNotification = RegisterSuspendResumeNotification(&parameters, DEVICE_NOTIFY_CALLBACK);
  if (!m_powerNotification) {
    WindowsUtils::windowsLog("Failed to register for suspend and resume notices");
    return;
  }

  logger.debug() << "Watching for wake-ups";
}

void WindowsNetworkWatcher::logState() const {
  if (m_powerNotification) {
    logger.info() << "The notice for wake-ups is registered";
  } else {
    logger.warning() << "The notice for wake-ups is not registered";
  }
}

void WindowsNetworkWatcher::onResumed() {
  logger.debug() << "The computer woke up";
  m_wakeupTimer.start(wakeupDelayMsec);
}

// Reconnecting without a network would fail and end a tunnel that could have recovered.
void WindowsNetworkWatcher::reportWakeup() {
  const QNetworkInterface iface = NetworkUtilities::getGatewayAndIface().second;
  if (!iface.isValid() || !iface.flags().testFlag(QNetworkInterface::IsUp)) {
    m_wakeupTimer.start(wakeupRetryMsec);
    return;
  }

  logger.debug() << "The network is back after a wake-up";
  emit wakeup();
}

// static
void WindowsNetworkWatcher::wlanCallback(PWLAN_NOTIFICATION_DATA data,
                                         PVOID context) {
  logger.debug() << "Callback";

  WindowsNetworkWatcher* that = static_cast<WindowsNetworkWatcher*>(context);
  Q_ASSERT(that);

  that->processWlan(data);
}

void WindowsNetworkWatcher::processWlan(PWLAN_NOTIFICATION_DATA data) {
  logger.debug() << "Processing wlan data";

  if (!isActive()) {
    logger.debug() << "The watcher is off";
    return;
  }

  if (data->NotificationSource != WLAN_NOTIFICATION_SOURCE_MSM) {
    logger.debug() << "The wlan source is not MSM";
    return;
  }

  if (data->NotificationCode != wlan_notification_msm_connected) {
    logger.debug() << "Wlan unprocessed code: " << data->NotificationCode;
    return;
  }

  PWLAN_CONNECTION_ATTRIBUTES connectionInfo = nullptr;
  DWORD connectionInfoSize = sizeof(WLAN_CONNECTION_ATTRIBUTES);
  WLAN_OPCODE_VALUE_TYPE opCode = wlan_opcode_value_type_invalid;

  DWORD result = WlanQueryInterface(
      m_wlanHandle, &data->InterfaceGuid, wlan_intf_opcode_current_connection,
      nullptr, &connectionInfoSize, (PVOID*)&connectionInfo, &opCode);
  if (result != ERROR_SUCCESS) {
    WindowsUtils::windowsLog("Failed to query the interface");
    return;
  }

  auto guard = qScopeGuard([&] { WlanFreeMemory(connectionInfo); });

  QString bssid;
  for (size_t i = 0;
       i < sizeof(connectionInfo->wlanAssociationAttributes.dot11Bssid); ++i) {
    if (i == 5) {
      bssid.append(QString::asprintf(
          "%.2X\n", connectionInfo->wlanAssociationAttributes.dot11Bssid[i]));
    } else {
      bssid.append(QString::asprintf(
          "%.2X-", connectionInfo->wlanAssociationAttributes.dot11Bssid[i]));
    }
  }
  if (bssid != m_lastBSSID) {
    emit networkChanged(bssid);
    m_lastBSSID = bssid;
  }

  if (connectionInfo->wlanSecurityAttributes.dot11AuthAlgorithm !=
          DOT11_AUTH_ALGO_80211_OPEN &&
      connectionInfo->wlanSecurityAttributes.dot11CipherAlgorithm !=
          DOT11_CIPHER_ALGO_WEP &&
      connectionInfo->wlanSecurityAttributes.dot11CipherAlgorithm !=
          DOT11_CIPHER_ALGO_WEP40 &&
      connectionInfo->wlanSecurityAttributes.dot11CipherAlgorithm !=
          DOT11_CIPHER_ALGO_WEP104) {
    logger.debug() << "The network is secure enough";
    return;
  }

  QString ssid;
  for (size_t i = 0;
       i < connectionInfo->wlanAssociationAttributes.dot11Ssid.uSSIDLength;
       ++i) {
    ssid.append(QString::asprintf(
        "%c",
        (char)connectionInfo->wlanAssociationAttributes.dot11Ssid.ucSSID[i]));
  }

  logger.debug() << "Unsecure network:" << logger.sensitive(ssid)
                 << "id:" << logger.sensitive(bssid);
  emit unsecuredNetwork(ssid, bssid);
}
