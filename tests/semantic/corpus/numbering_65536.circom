pragma circom 2.2.3;

template Numbering65536() {
    signal input a[65540];
    signal output o;
    // Without O1 compaction a[i] is wire i + 2, so this row spans wires 2, 3,
    // 255..257 and 65535..65539. O1 removes the unused inputs.
    o <== (a[0] + a[253] + a[254] + a[255] + a[65533] + a[65534] + a[65535] + a[65536] + a[65537]) * a[1];
}

component main = Numbering65536();
