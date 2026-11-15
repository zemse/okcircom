pragma circom 2.2.3;
pragma custom_templates;

// Witness code in a custom template: functions, loops, branches, logs and asserts.
function bits(x, n) {
    var count = 0;
    for (var i = 0; i < n; i++) {
        count += (x >> i) & 1;
    }
    return count;
}

template custom Popcount(n) {
    signal input in;
    signal output out;
    signal output parity;
    var c = bits(in, n);
    assert(c <= n);
    if (c % 2 == 0) {
        parity <-- 0;
    } else {
        parity <-- 1;
    }
    log("popcount", c);
    out <-- c;
}

template Main() {
    signal input a;
    signal output o;
    signal output p;
    component g = Popcount(8);
    g.in <== a;
    o <== g.out * g.out;
    p <== g.parity;
}

component main = Main();
