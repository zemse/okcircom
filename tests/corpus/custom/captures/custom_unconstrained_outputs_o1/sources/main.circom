pragma circom 2.2.3;
pragma custom_templates;

// Custom outputs no row uses keep their wires.
template custom Fan() {
    signal input a;
    signal output o[3];
    for (var i = 0; i < 3; i++) {
        o[i] <-- a + i;
    }
}

template Main() {
    signal input a;
    signal output o;
    component f = Fan();
    f.a <== a;
    o <== f.o[1];
}

component main = Main();
