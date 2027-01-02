`medaka test <directory>` no longer reports a file against an import's old text when an
earlier test of the same run rewrote that import. The later file is now built again, and
gives the answer it gives when you run it alone.
