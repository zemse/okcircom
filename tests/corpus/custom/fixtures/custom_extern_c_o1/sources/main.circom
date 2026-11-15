pragma circom 2.2.3;
pragma custom_templates;

// `extern_c` only changes C code; constraints and artifacts are a custom template's.
template custom extern_c Ext(k) {
    signal input a;
    signal output o;
    o <-- a + k;
}

template Main() {
    signal input a;
    signal output o;
    component e = Ext(5);
    e.a <== a;
    o <== e.o * a;
}

component main = Main();
