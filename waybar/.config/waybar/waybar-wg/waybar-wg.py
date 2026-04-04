#!/usr/bin/env python3

import argparse
import subprocess
import os
import json

def get_configs():
    files = os.listdir('/etc/wireguard')
    file_names = [os.path.splitext(file)[0] for file in files if os.path.isfile(os.path.join('/etc/wireguard', file))]

    return file_names

def get_current():
    f = open("/home/joar/.config/waybar/current", "r")
    try:
        return int(f.read())
    except:
        return 0

def get_current_name():
    return get_configs()[get_current()]

def set_next():
    current = get_current()
    next_current = 0 if current + 1 >= len(get_configs()) else current + 1

    with open("/home/joar/.config/waybar/current", "w") as f:
        f.write(str(next_current))

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("-s", "--status", action="store_true")
    parser.add_argument("-n", "--next", action="store_true")
    parser.add_argument("-c", "--connectdisconnect", action="store_true")

    args = parser.parse_args()
    output = subprocess.check_output(['/usr/local/bin/wg-show'])
    output = output.decode('utf-8')

    connected = bool(output.strip())

    if connected:
        interface_use = output.split('\n')[0].split(':')[1].replace(' ', '', 1)

    if args.status:
        if connected:
            last_handshake = output.split('\n')[9].split(':')[1].replace(' ', '', 1).replace(" minute", "m").replace(" minutes", "m").replace(" seconds", "s")

            transfer = output.split('\n')[10].split(':')[1].replace(' ', '', 1)
            transfer = transfer.split(',')
            transfer_down = transfer[0].split(' ')
            transfer_up = transfer[1].split(' ')
            transfer_down = f'{transfer_down[0]} {transfer_down[1]}'
            transfer_up = f'{transfer_up[1]} {transfer_up[2]}'


            print(json.dumps({'text': f'🤝 {last_handshake} | ⇆ {interface_use} | ⇈ {transfer_up} ⇊ {transfer_down}'}))

        else:
            print(json.dumps({'text':f'⇆ {get_current_name()}'}))


    if args.connectdisconnect:
        if connected:
            interface_use = output.split('\n')[0].split(':')[1].replace(' ', '', 1)
            subprocess.call(['sudo', 'wg-quick', 'down', interface_use])
        else:
            subprocess.call(['sudo', 'wg-quick', 'up', get_current_name()])

    if args.next:
        set_next()

if __name__ == "__main__":
    main()
