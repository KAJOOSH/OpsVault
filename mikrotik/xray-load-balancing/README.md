# Xray Load Balancing و Failover در MikroTik

اسکریپت مستقل RouterOS 7 برای توزیع اتصال‌های TCP بین سرورهای Xray، بررسی سلامت مقصدها و جابه‌جایی خودکار در زمان خرابی. این اسکریپت با GRE یا EoIP فعال و یک مسیر WAN موجود کار می‌کند.

## تنظیمات اولیه

در ابتدای فایل [`xray-load-balancing-failover.rsc`](./xray-load-balancing-failover.rsc) بخش `SETTINGS` را ویرایش کنید.

| پارامتر | مقدار اولیه | کاربرد |
|---|---|---|
| `backendIP` | `192.0.2.10` | IP نمونهٔ سرور Xray؛ پیش از نصب جایگزین کنید. |
| `backendPort` | `80` | پورت سرویس Xray و Health Check تمام مقصدها |
| `frontendPort` | `$backendPort` | پورت ورودی از سمت تونل؛ در صورت نیاز عدد مستقلی تعیین کنید. |
| `tunnelLocalIP` | `10.10.10.2` | آدرس روتر روی تونل |
| `tunnelPeerIP` | `10.10.10.1` | آدرس مبدأ ترافیک از سمت تونل |
| `tunnelInterface` | `auto` | تشخیص اینترفیس از روی آدرس محلی؛ می‌توان نام اینترفیس را مشخص کرد. |
| `wanInterface` | `ether1` | اینترفیس خروجی به سمت سرورهای Xray |

آدرس `192.0.2.10` برای مثال درج شده است. تونل، آدرس‌دهی، مسیریابی WAN و سرویس Xray باید پیش از نصب برقرار باشند. برای همهٔ اعضای یک Pool از یک پورت TCP یکسان استفاده کنید.

## نصب

ابتدا خروجی تنظیمات فعلی روتر را ذخیره کنید و فایل RSC را در بخش **Files** قرار دهید.

```routeros
/export file=xray-lb-before
/import file-name=xray-load-balancing-failover.rsc verbose=yes dry-run
/import file-name=xray-load-balancing-failover.rsc verbose=yes
```

اجرای `dry-run` نحو فرمان‌ها را بررسی می‌کند. در نصب واقعی، مقصد اولیه قبل از فعال‌سازی مسیر آزمایش می‌شود. در صورت شکست نصب، تنظیمات مرحله‌ای ایجادشده توسط اسکریپت پاک می‌شوند.

قواعد اختصاصی در ابتدای مسیر مرتبط با سرویس قرار می‌گیرند و قواعد قبلی روتر برای امکان بازگشت حفظ می‌شوند. اجرای مجدد فایل، Pool نصب‌شده را بازنویسی نمی‌کند.

## مدیریت مقصدها

مرجع تنظیم مقصدها، لیست `XRAY-BACKENDS` در **IP → Firewall → Address Lists** است. فقط IPهای ثابت IPv4 و فعال در این لیست وارد بررسی سلامت می‌شوند.

افزودن یک مقصد نمونه

```routeros
/ip/firewall/address-list/add list=XRAY-BACKENDS address=198.51.100.20
```

خارج‌کردن موقت و بازگرداندن مقصد

```routeros
/ip/firewall/address-list/disable [find where list=XRAY-BACKENDS and address=198.51.100.20]
/ip/firewall/address-list/enable [find where list=XRAY-BACKENDS and address=198.51.100.20]
```

حذف دائمی مقصد پس از خارج‌کردن آن از چرخه

```routeros
/ip/firewall/address-list/remove [find where list=XRAY-BACKENDS and address=198.51.100.20]
```

برای جایگزینی تنها سرور فعال، ابتدا عضو جدید را اضافه کنید. پس از تأیید سلامت و واردشدن آن به Pool، عضو قبلی را غیرفعال یا حذف کنید.

## رفتار Load Balancing و Failover

- Netwatch هر ۳ ثانیه اتصال TCP به پورت مشترک مقصدها را بررسی می‌کند. مهلت هر تست ۲ ثانیه است.
- Scheduler هر ۳ ثانیه لیست و وضعیت Netwatch را می‌خواند. مقصد جدید یا بازیابی‌شده باید حداقل ۶ ثانیه سالم باشد.
- توزیع بار با PCC و بر اساس اتصال جدید انجام می‌شود. اگر `N` سرور سالم باشد، سهم هدف هر سرور `1/N` است.
- قواعد جدید NAT ابتدا در زنجیرهٔ غیرفعال ساخته و بررسی می‌شوند، سپس Dispatcher به آن زنجیره منتقل می‌شود.
- Source NAT و قواعد اتصال جدید از همان Address List استفاده می‌کنند. قواعد Established اجازه می‌دهند اتصال‌های قبلی هنگام حذف یک مقصد به‌صورت طبیعی پایان یابند.
- در صورت قطع کامل همهٔ مقصدها، آخرین زنجیرهٔ کامل حفظ می‌شود. برای Failover واقعی حداقل دو مقصد سالم لازم است.

Health Check وضعیت باز بودن پورت TCP را می‌سنجد. اعتبار UUID، TLS و عملکرد داخلی Xray به تست جداگانهٔ خود سرویس نیاز دارد. اتصال TCP در حال استفاده از سرور خراب به سرور دیگر منتقل نمی‌شود و کلاینت باید دوباره اتصال برقرار کند. Connection Tracking در این اسکریپت پاک نمی‌شود.

## بررسی وضعیت

```routeros
/tool/netwatch/print stats where name~"^XRAY-HEALTH-"
/system/scheduler/print detail where name="XRAY-LB-sync"
/ip/firewall/nat/print stats where comment~"^XRAY-LB"
/ip/firewall/address-list/print where list="XRAY-BACKENDS"
/log/print where topics~"script" and message~"XRAY-LB: active pool"
```

برای توقف دستی سازوکار مدیریت‌شده، ابتدا Scheduler و سپس Dispatcher را غیرفعال کنید. اگر لازم است به قواعد قبلی برگردید، Source NAT و Filterهای مدیریت‌شده را نیز غیرفعال کنید.

```routeros
/system/scheduler/disable [find where name="XRAY-LB-sync"]
/ip/firewall/nat/disable [find where comment="XRAY-LB dispatcher"]
/ip/firewall/nat/disable [find where comment="XRAY-LB pool srcnat"]
/ip/firewall/filter/disable [find where comment~"^XRAY-LB filter"]
```

## آزمون‌ها

منطق تقسیم بار، حذف و اضافه، بازگشت مقصد و حفظ اتصال‌های قبلی با آزمون‌های Node.js شبیه‌سازی می‌شود.

```powershell
node --test .\tests\pool.test.cjs
```

فایل نهایی با `import ... dry-run` و اجرای واقعی روی یک CHR مستقل RouterOS `7.25.3` و پورت‌های ورودی `18080` و مقصد `18081` آزمایش شد.

- نصب روی روتر دارای NAT و Firewall قبلی و روتر بدون Rule قبلی موفق بود.
- اتصال برقرار در زمان نصب، هر ۳۵ درخواست آزمایشی را پاسخ داد. اتصال برقرار هنگام حذف عضو نیز هر ۲۰ درخواست را بدون تغییر مقصد پاسخ داد.
- در توزیع واقعی بین سه سرور، ۵۵، ۶۵ و ۶۰ اتصال از ۱۸۰ اتصال به مقصدها رسیدند.
- پس از قطع واقعی پردازهٔ مقصد دوم و تثبیت مسیر، هر ۱۰۰ اتصال آزمایشی موفق بودند و به نسبت ۵۱ و ۴۹ بین دو مقصد سالم تقسیم شدند. پس از روشن‌شدن دوبارهٔ مقصد، تست هر سه سرور موفق شد.
- حذف و اضافهٔ عضو، اجرای مجدد بدون ایجاد Rule تکراری و پاک‌شدن تنظیمات مرحله‌ای در صورت دسترس‌ناپذیری مقصد اولیه نیز تأیید شدند.

در آزمون فشار هم‌زمان با تغییر Rule، ۳۲ اتصال از ۱۰۰ اتصال با TCP Reset روبه‌رو شدند. پس از حدود ۳ ثانیه تثبیت مسیر، آزمون مجدد ۱۰۰ اتصال بدون خطا انجام شد. به همین دلیل، خطاهای کوتاه‌مدت در زمان خرابی واقعی همچنان ممکن است رخ دهند.

مستندات رسمی [Netwatch](https://manual.mikrotik.com/docs/diagnostics-monitoring-and-troubleshooting/netwatch/)، [PCC](https://manual.mikrotik.com/docs/high-availability-solutions/load-balancing/per-connection-classifier/) و [Import](https://manual.mikrotik.com/docs/getting-started/configuration-management/)
