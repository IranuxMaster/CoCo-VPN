# برگشت به نسخهٔ قبلی / Going back a version

این صفحه از روی کد نوشته شده است و هیچ‌کدام از مراحل آن هنوز امتحان نشده‌اند. نسخهٔ قدیمی‌تر اصلاح‌های نسخهٔ تازه را ندارد؛ فقط وقتی برگردید که نسخهٔ تازه برایتان کار نمی‌کند.

## پیش از شروع

1. در CoCo اتصال را قطع کنید.
2. از صفحهٔ «پشتیبان‌گیری» در تنظیمات یک پشتیبان بگیرید. این فایل رمزها و کلیدهای سرورهای شما را دارد؛ آن را جای امنی نگه دارید و برای کسی نفرستید.
3. فایل نصب نسخهٔ قبلی را از همان صفحهٔ دریافت بگیرید و SHA-256 آن را با مقدار نوشته‌شده مقایسه کنید.

## ویندوز

فایل نصب نسخهٔ قبلی را اجرا کنید. نصاب اول نسخهٔ فعلی را برمی‌دارد. سرورها و تنظیمات روی کامپیوتر می‌مانند. اگر بعد از نصب آن‌ها را ندیدید، پشتیبان را بازیابی کنید؛ بازیابی همهٔ تنظیمات فعلی را جایگزین می‌کند.

## اندروید

اندروید نسخهٔ قدیمی‌تر را روی نسخهٔ تازه نصب نمی‌کند. CoCo را حذف کنید، نسخهٔ قبلی را نصب کنید و پشتیبان را بازیابی کنید. **با حذف برنامه همهٔ تنظیمات پاک می‌شود، پس پشتیبان را حتماً پیش از حذف بگیرید و بیرون از برنامه ذخیره کنید.**

## سرور

لازم نیست کاری روی سرور انجام دهید. عوض کردن نسخهٔ برنامه سرور را تغییر نمی‌دهد. اگر در نسخهٔ تازه روشی را روی سرور نصب کرده‌اید که نسخهٔ قبلی آن را ندارد، آن روش در نسخهٔ قبلی دیده نمی‌شود یا کار نمی‌کند. برای درست کردن اتصال، روش را از سرور حذف نکنید: با حذف آن کلیدهایش از بین می‌رود و همهٔ حساب‌های آن از کار می‌افتد.

---

This page was written from the code; none of its steps has been tried yet. An older version lacks the fixes of the newer
one, so go back only when the newer one does not work for you.

## Before you start

1. Disconnect in CoCo.
2. Make a backup on the Backup page in the settings. The file holds the passwords and keys of your servers: keep it safe
   and send it to nobody.
3. Get the installer of the earlier version from the same download page and compare its SHA-256 with the value there.

## Windows

Run the installer of the earlier version. It removes the installed version first. Your servers and settings stay on the
computer. If they do not show up afterwards, restore the backup; restoring replaces all current settings.

## Android

Android does not install an older version over a newer one. Uninstall CoCo, install the earlier version and restore the
backup. **Uninstalling deletes all settings, so make the backup first and save it outside the app.**

## The server

Nothing has to be done on the server: changing the app's version does not change it. A method that you installed with
the newer version and that the earlier one does not know is missing or does not work there. Do not remove a method from
the server to repair a connection: its keys are deleted with it, and every account of it stops working.

## For developers

- The Windows installer has no version check and its uninstall step deletes the logs and the
  service's own working files, no settings. Settings are in
  `HKCU\Software\CoCoVPN\CoCoVPN`, their key is in the Windows credential store.
- The settings have no version number and 0.x has no migration step. A change that an earlier version cannot read has to
  be named in the release notes and here.
- A backup holds the `Conf/`, `Servers/` and `Sharing/` settings, not the `Webpack/` ones.
- `APP_ANDROID_VERSION_CODE` rises with every release, which is why Android refuses the older file.
