pragma circom 2.2.3;

template Numbering256() {
    signal input a[300];
    signal output wide;
    signal output o;
    signal t[260];
    var lc = 0;
    for (var i = 0; i < 300; i++) {
        lc += (i + 1) * a[i];
    }
    wide <== lc;
    o <== (a[0] + a[252] + a[253] + a[254] + a[255] + a[299]) * a[1];
    for (var i = 0; i < 260; i++) {
        t[i] <== a[i] * a[i + 1];
    }
}

component main = Numbering256();
