// ble-adv: broadcast BLE manufacturer-data adverts for owly's AirDrop wake-up.
// Reads lines on stdin:
//   ADV <company-hex> <data-hex>   start advertising (replaces any current advert)
//   STOP                           stop advertising
// Writes status lines on stdout. Exits (and stops advertising) when stdin closes.
using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Devices.Bluetooth.Advertisement;

BluetoothLEAdvertisementPublisher? publisher = null;

void Stop()
{
    if (publisher is null) return;
    if (publisher.Status is BluetoothLEAdvertisementPublisherStatus.Started
                         or BluetoothLEAdvertisementPublisherStatus.Waiting)
        publisher.Stop();
    publisher = null;
    Console.WriteLine("STOPPED");
}

Console.WriteLine("READY");
string? line;
while ((line = Console.ReadLine()) != null)
{
    var parts = line.Trim().TrimStart('﻿').Split(' ', StringSplitOptions.RemoveEmptyEntries);
    if (parts.Length == 0) continue;
    try
    {
        switch (parts[0].ToUpperInvariant())
        {
            case "ADV" when parts.Length == 3:
                Stop();
                ushort company = Convert.ToUInt16(parts[1], 16);
                byte[] data = Convert.FromHexString(parts[2]);
                var adv = new BluetoothLEAdvertisement();
                adv.ManufacturerData.Add(new BluetoothLEManufacturerData(company, data.AsBuffer()));
                var p = new BluetoothLEAdvertisementPublisher(adv);
                p.StatusChanged += (_, e) =>
                    Console.WriteLine($"STATUS {e.Status} {e.Error}");
                p.Start();
                publisher = p;
                Console.WriteLine($"ADVERTISING {company:x4} {data.Length}");
                break;
            case "STOP":
                Stop();
                break;
            default:
                Console.WriteLine($"ERROR bad command: {line}");
                break;
        }
    }
    catch (Exception ex)
    {
        Console.WriteLine($"ERROR {ex.GetType().Name}: {ex.Message}");
    }
}
Stop();
