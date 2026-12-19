# نصب MikroTik CHR روی VPS

اسکریپت نصب، آخرین نسخه Stable شاخه RouterOS 7 را مستقیماً از MikroTik دریافت می‌کند و روی دیسک VPS قرار می‌دهد. نسخه پایدار در زمان تهیه این راهنما `7.25.3` است.

[دریافت مستقیم اسکریپت نصب (Raw)](https://raw.githubusercontent.com/KAJOOSH/OpsVault/refs/heads/main/mikrotik/chr/install-chr.sh)

## پیش‌نیاز نصب

> نصب پس از بررسی‌های اولیه به‌صورت خودکار شروع می‌شود و تمام اطلاعات دیسک سیستم حذف خواهد شد. از VPS یک Snapshot بگیرید و از دسترسی به کنسول VNC/KVM پنل مطمئن شوید. در فایروال شرکت میزبان دسترسی SSH و WinBox را از IP مدیریتی خود مجاز کنید.

برای VPS با پردازنده x86_64 از Legacy BIOS/SeaBIOS و برای ARM64 از UEFI با Secure Boot غیرفعال استفاده کنید. اسکریپت IP اصلی، Prefix، Gateway، MAC کارت شبکه و DNS لینوکس را بررسی و حالت DHCP یا Static را خودکار انتخاب می‌کند.

## روش اول، نصب مستقیم از لینوکس VPS

در این روش نیازی به Rescue Mode پنل نیست. اسکریپت دیسک سیستم‌عامل فعال را از مسیر Root تشخیص می‌دهد، تصویر CHR و درایورهای لازم را در یک محیط نصب RAM آماده می‌کند و با `kexec` لینوکس را به‌صورت عادی خاموش می‌کند. پس از ورود به محیط RAM، دیسک از روی اندازه و اثر انگشت جدول پارتیشن شناسایی، بررسی و نوشته می‌شود. ریبوت نهایی پس از تأیید محتوای دیسک خودکار انجام می‌شود.

در Debian/Ubuntu در صورت نبودن ابزارها، ابتدا این بسته‌ها را نصب کنید.

```bash
apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends curl unzip util-linux iproute2 coreutils kexec-tools cpio busybox-static kmod gzip
```

با کاربر `root` دستور زیر را روی لینوکس فعلی VPS اجرا کنید.

```bash
curl -fsSL https://raw.githubusercontent.com/KAJOOSH/OpsVault/refs/heads/main/mikrotik/chr/install-chr.sh -o /tmp/install-chr.sh && bash /tmp/install-chr.sh --live
```

برای بررسی امکان بارگذاری محیط RAM بدون پاک کردن دیسک یا ریبوت، از دستور زیر استفاده کنید.

```bash
bash /tmp/install-chr.sh --live --check
```

مشخصات دیسک، IP و رمز عبور نمایش‌داده‌شده را از خروجی ترمینال ذخیره کنید. نصب خودکار شروع می‌شود، ارتباط SSH قطع خواهد شد و می‌توانید پیشرفت نصب را از کنسول پنل مشاهده کنید. این روش به لینوکس مبتنی بر systemd، هسته نصب‌شده مطابق هسته در حال اجرا، امکان `kexec` و RAM کافی (معمولاً ۵۱۲ مگابایت به بالا، ترجیحاً ۱ گیگابایت) نیاز دارد. اگر `kexec` در کرنل یا شرکت میزبان غیرفعال باشد، از روش دوم استفاده کنید.

## روش دوم، نصب از Rescue Mode

در پنل VPS حالت **Rescue Mode** یا یک ISO زنده لینوکس را فعال کنید و با کاربر `root` وارد آن شوید. با اجرای دستور زیر، اسکریپت دیسک را بررسی و نصب را خودکار آغاز می‌کند.

```bash
curl -fsSL https://raw.githubusercontent.com/KAJOOSH/OpsVault/refs/heads/main/mikrotik/chr/install-chr.sh -o /tmp/install-chr.sh && bash /tmp/install-chr.sh --rescue
```

پس از نمایش پیام موفقیت، Rescue Mode را در پنل غیرفعال یا ISO زنده را جدا کنید، دیسک VPS را در اولویت بوت قرار دهید و دستور زیر را اجرا کنید.

```bash
reboot
```

## گزینه‌های نصب

دستور زیر دیسک، نسخه، فایل دانلودشده و شرایط نصب Rescue را بدون تغییر دیسک مقصد بررسی می‌کند.

```bash
bash /tmp/install-chr.sh --check
```

اگر VPS بیش از یک دیسک دارد، نام و ظرفیت دیسک‌ها را با `lsblk` بررسی و دیسک سیستم را مشخص کنید.

```bash
bash /tmp/install-chr.sh --disk /dev/vda
```

تشخیص DHCP یا Static به‌صورت خودکار انجام می‌شود. در صورت نیاز می‌توانید حالت شبکه را در هر دو روش به‌طور دستی تعیین کنید. هنگام تشخیص DHCP، اسکریپت کارت شبکه را با MAC مشخص می‌کند و در صورت Gateway خارج از Subnet، تنظیم Route لازم را در اسکریپت اجاره DHCP قرار می‌دهد. اگر شناسه DHCP Client در Lease فعلی systemd-networkd در دسترس باشد، برای حفظ اجاره قبلی همان شناسه استفاده می‌شود.

برای اجبار DHCP در لینوکس فعال این دستور را اجرا کنید (در Rescue از `--rescue` استفاده کنید).

```bash
bash /tmp/install-chr.sh --live --dhcp
```

برای اجبار IPv4 ثابت از گزینه `--static` استفاده کنید. اسکریپت IP، Prefix، Gateway و MAC رابط شبکه را از لینوکس یا Rescue می‌خواند و در ترمینال نمایش می‌دهد. برای بررسی تنظیمات Static پیش از نصب می‌توانید گزینه `--check` را نیز اضافه کنید.

```bash
bash /tmp/install-chr.sh --live --static
```

اگر IP یا Gateway فعلی با اطلاعات اصلی VPS متفاوت است، مقادیر واقعی پنل را مانند دستور زیر وارد کنید.

```bash
bash /tmp/install-chr.sh --live --static --address 203.0.113.10/32 --gateway 203.0.113.1
```

در تصاویر CHR دارای فایل اولیه `rw/autorun.scr`، تنظیمات شبکه، فعال بودن SSH و WinBox و رمز عبور تصادفی قوی برای کاربر `admin` پیش از بوت آماده می‌شوند. بلوک دستورهای RouterOS و رمز عبور نمایش‌داده‌شده را ذخیره کنید. برای IPهای `/32` و Gateway خارج از Subnet نیز مسیر لازم تولید می‌شود.

اگر تصویر رسمی (از جمله نسخه فعلی ARM64) فایل اولیه نداشته باشد، DHCP عادی تک‌کارت‌شبکه‌ای از تنظیمات پیش‌فرض CHR استفاده می‌کند. در موارد نیازمند تنظیمات اولیه خاص، اسکریپت قبل از پاک کردن دیسک متوقف می‌شود. در صورت داشتن کنسول پنل و تمایل به تنظیم دستی، گزینه `--console-network` را اضافه کنید و بعد از بوت بلوک تنظیمات ذخیره‌شده را در کنسول وارد کنید.

## پس از بوت

با WinBox یا SSH به IP شناسایی‌شده متصل شوید و از نام کاربری `admin` و رمز عبور نمایش‌داده‌شده استفاده کنید. اگر تنظیمات اولیه تصویر اجرا نشده است، از کنسول پنل با رمز اولیه خالی وارد شوید و فوراً رمز عبور قوی تعیین کنید. در DHCP، IP اختصاص‌یافته نهایی را از پنل شرکت میزبان یا کنسول بررسی کنید. سپس وضعیت شبکه و نسخه نصب‌شده را با دستورهای زیر بررسی کنید.

```routeros
/system/resource/print
/interface/ethernet/print
/ip/address/print
/ip/dhcp-client/print
/ip/route/print where dst-address=0.0.0.0/0
```

اگر روتر بوت شده ولی SSH یا WinBox در دسترس نیست، در کنسول وضعیت DHCP و IP را بررسی کنید. در شبکه Static بلوک تنظیمات ذخیره‌شده را اجرا کنید و DNS شرکت میزبان را نیز بررسی کنید. اگر MAC کارت شبکه تغییر کرده است، ابتدا نام و MAC رابط جدید را با `/interface/ethernet/print` پیدا کنید و بلوک تنظیمات را متناسب با آن اصلاح کنید.

## رفع مشکلات نصب و بوت

- در Rescue Mode پارتیشن‌های مقصد را Unmount و Swap، LVM یا RAID فعال روی آن دیسک را غیرفعال کنید. در حالت Live، عملیات نوشتن پس از ورود به محیط RAM انجام می‌شود. در صورت خرابی نوشتن یا اعتبارسنجی، نصب‌کننده در RAM می‌ماند تا از کنسول بتوان مشکل را بررسی کرد.
- اسکریپت نسخه Stable، SHA-256 رسمی، آرشیو ZIP و تصویر RAW را بررسی می‌کند. روی BIOS علاوه بر امضای MBR، کد بوت، پارتیشن فعال و امضای سکتور بوت آن بررسی می‌شوند. بخش بوت رسمی پس از آماده‌سازی شبکه دوباره اعتبارسنجی می‌شود.
- نوشتن دیسک در Rescue و RAM با ابزارهای GNU و I/O مستقیم انجام می‌شود. امضای MBR پیش از شروع نوشتن پاک نمی‌شود. ریبوت تنها پس از خواندن بدون Cache بلوک بوت و تطابق SHA-256 تمام تصویر انجام می‌شود.
- پیکربندی شبکه در `autorun.scr` به شکل یک عبارت کامل RouterOS اجرا می‌شود تا متغیرهای رابط شبکه، DHCP و IP ثابت هنگام اولین بوت به‌درستی اعمال شوند.
- اگر نسخه قبلی در SeaBIOS خطای `Boot failed: not a bootable disk` نمایش داده است، از Rescue Mode یا Reinstall Server پنل برای بازیابی دسترسی استفاده کنید و نسخه جدید اسکریپت را دریافت کنید. در نسخه قبلی، BusyBox می‌توانست فرمان `dd` را به‌جای ابزار GNU اجرا و پس از حذف امضای دیسک متوقف کند.
- تصویر رسمی x86_64 فعلی پارتیشن بوت ext دارد. برای VPSهای x86_64 که فقط UEFI ارائه می‌کنند، این اسکریپت پیش از حذف اطلاعات متوقف می‌شود. از شرکت میزبان درباره فعال کردن Legacy BIOS یا ارائه تصویر آماده CHR سؤال کنید.
- اگر VPS بعد از نصب بوت نمی‌شود، در کنسول پنل ترتیب بوت، حالت BIOS/UEFI و کنترلر دیسک را بررسی کنید. CHR به ماشین مجازی کامل (مانند KVM) و کنترلر سازگار نیاز دارد. LXC/OpenVZ و دیسک با سکتور منطقی ۴ کیلوبایت پشتیبانی نمی‌شوند.
- در صورت نبودن ابزارهای ضروری در Rescue مبتنی بر Debian/Ubuntu می‌توان آن‌ها را با `apt-get update && apt-get install -y curl unzip util-linux iproute2 coreutils` نصب کرد.
- تشخیص شبکه برای IPv4 روی کارت شبکه مستقیم VPS انجام می‌شود. اگر Rescue از IP موقت استفاده می‌کند، مقادیر اصلی شرکت میزبان را با گزینه‌های Static وارد کنید. شبکه‌های VLAN/Bond/Bridge، IPv6-only و تنظیمات اختصاصی DHCP در بعضی میزبان‌ها نیازمند تنظیمات مخصوص همان سرویس هستند.

مستندات رسمی [CHR Installation](https://manual.mikrotik.com/docs/getting-started/installation-and-upgrade/install/chr-installation/)، [DHCP Client](https://manual.mikrotik.com/docs/network-management/dhcp/client/)، [Linux initramfs](https://docs.kernel.org/filesystems/ramfs-rootfs-initramfs.html)، [kexec](https://manpages.debian.org/bookworm/kexec-tools/kexec.8.en.html) و [نسخه‌های Stable](https://mikrotik.com/download/changelogs?channelFilter=stable).
