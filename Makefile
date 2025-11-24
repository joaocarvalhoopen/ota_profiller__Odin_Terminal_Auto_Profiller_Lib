all:
#	odin build . -out:ota_prof -debug   
#	odin build . -out:ota_prof -o:speed
	odin build . -out:ota_prof -o:speed -no-bounds-check

clean:
	rm -f ./ota_prof

run:
	./ota_prof
