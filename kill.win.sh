netstat -nao | grep 6666 | awk '{print $(NF) }' | MSYS_NO_PATHCONV=1 xargs.exe -I% taskkill /pid % /f
