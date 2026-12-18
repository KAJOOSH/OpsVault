# نصب MikroTik CHR روی VPS

اسکریپت نصب، آخرین نسخه Stable شاخه RouterOS 7 را مستقیماً از MikroTik دریافت می‌کند و روی دیسک VPS قرار می‌دهد. نسخه پایدار در زمان تهیه این راهنما `7.25.3` است.

[دریافت مستقیم اسکریپت نصب (Raw)](https://raw.githubusercontent.com/KAJOOSH/OpsVault/refs/heads/main/mikrotik/chr/install-chr.sh)

## نصب سریع

> تمام اطلاعات دیسک انتخاب‌شده حذف می‌شود. از VPS یک Snapshot بگیرید و از دسترسی به کنسول VNC/KVM پنل مطمئن شوید. تا هنگام تعیین رمز عبور RouterOS، دسترسی عمومی به درگاه‌های مدیریتی را در فایروال پنل محدود کنید.

1. در پنل VPS حالت **Rescue Mode** یا یک ISO زنده لینوکس را فعال کنید و با کاربر `root` وارد آن شوید.
2. برای VPS با پردازنده x86_64 از Legacy BIOS/SeaBIOS و برای ARM64 از UEFI با Secure Boot غیرفعال استفاده کنید. حداقل ۵۱۲ مگابایت RAM پیشنهاد می‌شود.
3. دستور زیر را اجرا کنید. نوع شبکه (DHCP یا Static) را مطابق تنظیمات شرکت میزبان انتخاب کنید و پس از بررسی مشخصات، مسیر دیسک را برای تأیید وارد کنید.

```bash
curl -fsSL https://raw.githubusercontent.com/KAJOOSH/OpsVault/refs/heads/main/mikrotik/chr/install-chr.sh -o /tmp/install-chr.sh && bash /tmp/install-chr.sh
```

پس از نمایش پیام موفقیت، Rescue Mode را در پنل غیرفعال یا ISO زنده را جدا کنید، دیسک VPS را در اولویت بوت قرار دهید و دستور زیر را اجرا کنید.

```bash
reboot
```

## گزینه‌های نصب

دستور زیر دیسک، نسخه، فایل دانلودشده و شرایط نصب را بدون تغییر دیسک مقصد بررسی می‌کند.

```bash
bash /tmp/install-chr.sh --check
```

اگر VPS بیش از یک دیسک دارد، نام و ظرفیت دیسک‌ها را با `lsblk` بررسی و دیسک سیستم را مشخص کنید.

```bash
bash /tmp/install-chr.sh --disk /dev/vda
```

برای نصب با DHCP (حالت پیش‌فرض CHR روی `ether1`) این دستور را اجرا کنید.

```bash
bash /tmp/install-chr.sh --dhcp
```

برای نصب با IPv4 ثابت از گزینه `--static` استفاده کنید. اسکریپت IP، Prefix، Gateway و MAC رابط شبکه را از Rescue می‌خواند و در ترمینال نمایش می‌دهد. برای بررسی تنظیمات Static پیش از نصب می‌توانید گزینه `--check` را نیز اضافه کنید.

```bash
bash /tmp/install-chr.sh --static
```

اگر IP یا Gateway در محیط Rescue با اطلاعات اصلی VPS متفاوت است، مقادیر واقعی پنل را مانند دستور زیر وارد کنید.

```bash
bash /tmp/install-chr.sh --static --address 203.0.113.10/32 --gateway 203.0.113.1
```

در تصویر x86_64، اگر فایل اولیه `rw/autorun.scr` موجود و خالی باشد، تنظیمات Static در آن قرار می‌گیرند. بلوک دستورهای RouterOS که اسکریپت پیش از نصب نمایش می‌دهد را نگه دارید تا در صورت اجرا نشدن تنظیمات اولیه یا نصب ARM64 بتوانید آن را در کنسول VPS اجرا کنید. برای IPهای `/32` و Gateway خارج از Subnet نیز مسیر لازم تولید می‌شود.

## پس از بوت

از کنسول پنل با نام کاربری `admin` و رمز اولیه خالی وارد شوید و فوراً رمز عبور قوی تعیین کنید. سپس وضعیت شبکه و نسخه نصب‌شده را با دستورهای زیر بررسی کنید.

```routeros
/system/resource/print
/interface/ethernet/print
/ip/address/print
/ip/dhcp-client/print
/ip/route/print where dst-address=0.0.0.0/0
```

اگر روتر بوت شده ولی SSH یا WinBox در دسترس نیست، در کنسول وضعیت DHCP و IP را بررسی کنید. در شبکه Static بلوک تنظیمات ذخیره‌شده را اجرا کنید و DNS شرکت میزبان را نیز بررسی کنید. اگر MAC کارت شبکه تغییر کرده است، ابتدا نام و MAC رابط جدید را با `/interface/ethernet/print` پیدا کنید و بلوک تنظیمات را متناسب با آن اصلاح کنید.

## رفع مشکلات نصب و بوت

- اجرای اسکریپت روی دیسک فعال لینوکس متوقف می‌شود. در Rescue Mode پارتیشن‌های مقصد را Unmount و Swap، LVM یا RAID فعال روی آن دیسک را غیرفعال کنید.
- اسکریپت قبل از نوشتن، نسخه Stable، SHA-256 رسمی، آرشیو ZIP و تصویر RAW را بررسی می‌کند. پس از نوشتن نیز داده دیسک را با تصویر مقایسه می‌کند.
- تصویر رسمی x86_64 فعلی پارتیشن بوت ext دارد. برای VPSهای x86_64 که فقط UEFI ارائه می‌کنند، این اسکریپت پیش از حذف اطلاعات متوقف می‌شود. از شرکت میزبان درباره فعال کردن Legacy BIOS یا ارائه تصویر آماده CHR سؤال کنید.
- اگر VPS بعد از نصب بوت نمی‌شود، در کنسول پنل ترتیب بوت، حالت BIOS/UEFI و کنترلر دیسک را بررسی کنید. CHR به ماشین مجازی کامل (مانند KVM) و کنترلر سازگار نیاز دارد. LXC/OpenVZ و دیسک با سکتور منطقی ۴ کیلوبایت پشتیبانی نمی‌شوند.
- در صورت نبودن ابزارهای ضروری در Rescue مبتنی بر Debian/Ubuntu می‌توان آن‌ها را با `apt-get update && apt-get install -y curl unzip util-linux iproute2 coreutils` نصب کرد.

مستندات رسمی [CHR Installation](https://manual.mikrotik.com/docs/getting-started/installation-and-upgrade/install/chr-installation/)، [Hetzner Rescue Installation](https://manual.mikrotik.com/docs/getting-started/installation-and-upgrade/install/chr-installation/hetzner/) و [نسخه‌های Stable](https://mikrotik.com/download/changelogs?channelFilter=stable).
