#!/bin/bash
LIST=davs://xfer-archive.cr.cnaf.infn.it:8443/agata/$1

gfal-ls $LIST | while read dir; do
    subfolder=$(gfal-ls $LIST/$dir/)
    for crys in $subfolder ;do
	sf2=$(gfal-ls $LIST/$dir/$crys)
	for file in $sf2 ; do
      	    theFile=$(gfal-ls $LIST/$dir/$crys/$file)
	    for ff in $theFile;do
	  	echo $LIST/$dir/$crys/$file/$ff
	    done
	done
    done
done
