pragma circom 2.2.3;
pragma custom_templates;

// `custom parallel` is a custom template; `parallel` only changes generated code.
template custom parallel P(k) {
    signal input a;
    signal output o;
    o <-- a * k;
}

template Main() {
    signal input a;
    signal output o;
    component p = P(3);
    p.a <== a;
    o <== p.o + a;
}

component main = Main();
