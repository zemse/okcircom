pragma circom 2.2.3;
pragma custom_templates;

// Tagged inputs: input tag values specialize a custom template.
template custom Clamp() {
    signal input {maxbit} a;
    signal output o;
    o <-- a.maxbit;
}

template Main() {
    signal input x;
    signal output o;
    signal {maxbit} t1;
    signal {maxbit} t2;
    t1.maxbit = 8;
    t2.maxbit = 16;
    t1 <== x;
    t2 <== x;
    component c1 = Clamp();
    component c2 = Clamp();
    component c3 = Clamp();
    c1.a <== t1;
    c2.a <== t2;
    c3.a <== t1;
    o <== c1.o + c2.o + c3.o;
}

component main = Main();
