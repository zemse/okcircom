pragma circom 2.2.3;
pragma custom_templates;

// One specialization used by several components, and two custom templates.
template custom A(k) {
    signal input a;
    signal output o;
    o <-- a + k;
}

template custom B() {
    signal input a;
    signal input b;
    signal output o;
    o <-- a - b;
}

template Main() {
    signal input x;
    signal output o;
    component a1 = A(4);
    component a2 = A(4);
    component a3 = A(5);
    component b = B();
    a1.a <== x;
    a2.a <== a1.o;
    a3.a <== a2.o;
    b.a <== a3.o;
    b.b <== x;
    o <== b.o;
}

component main = Main();
